#import "image_utils.h"
#import "vcam_shared.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <ImageIO/ImageIO.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// Shared with the SpringBoard menu through settings.plist.
typedef NS_ENUM(NSUInteger, VCamMode) {
    VCamModeNone = 0,
    VCamModeImage,
    VCamModeVideo
};

static NSObject *sLock = nil;
static dispatch_once_t sLockOnce;
static CIContext *sRenderContext = nil;
static CGColorSpaceRef sRenderColorSpace = NULL;
static CIImage *sReplacementImage = nil;
static NSMutableDictionary<NSValue *, CIImage *> *sPhotoCompositions = nil;
static NSUInteger sRenderRevision = 0;
static CFTimeInterval sLastRenderErrorAt = 0.0;
static AVPlayer *sVideoPlayer = nil;
static AVPlayerItemVideoOutput *sVideoOutput = nil;
static id sVideoEndObserver = nil;
static CVPixelBufferRef sCurrentVideoBuffer = NULL;
static CGAffineTransform sVideoPreferredTransform = {1, 0, 0, 1, 0, 0};
static VCamMode sCurrentMode = VCamModeNone;
static BOOL sEnabled = NO;
static CGFloat sOffsetX = 0.0;
static CGFloat sOffsetY = 0.0;
static CGFloat sZoom = 1.0;
static NSInteger sRotation = 0;
static dispatch_queue_t sSettingsQueue = nil;
static CFTimeInterval sNextSettingsPollAt = 0.0;
static BOOL sSettingsRefreshPending = NO;
static NSUInteger sLoadGeneration = 0;
static BOOL sIsLoading = NO;
static NSString *sRequestedPath = nil;
static NSString *sLoadedPath = nil;
static BOOL sHasLoggedFirstRender = NO;
static dispatch_queue_t sVideoFrameQueue = nil;
static dispatch_source_t sVideoFrameTimer = nil;
static NSUInteger sVideoPumpGeneration = 0;
static BOOL sHasLoggedFirstVideoFrame = NO;
static CFTimeInterval sVideoWaitSince = 0.0;
static BOOL sReportedVideoWait = NO;
static CFTimeInterval sNextLoadRetryTime = 0.0;
static NSUInteger sLoadFailureCount = 0;
static CFTimeInterval sLastCameraFrameAt = 0.0;
static BOOL sVideoPlaybackPausedByUser = NO;

static void VCamEnsureState(void) {
    dispatch_once(&sLockOnce, ^{
        sLock = [[NSObject alloc] init];
        sPhotoCompositions = [NSMutableDictionary dictionary];
        sSettingsQueue = dispatch_queue_create("com.tinysweet.vcam.media-settings", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_attr_t videoQueueAttributes = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sVideoFrameQueue = dispatch_queue_create("com.tinysweet.vcam.video-frame-pump", videoQueueAttributes);
    });
}

static void VCamPrepareRenderContext(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sRenderContext = [CIContext contextWithOptions:@{
            kCIContextUseSoftwareRenderer: @NO,
            kCIContextCacheIntermediates: @NO
        }];
        sRenderColorSpace = CGColorSpaceCreateDeviceRGB();
    });
}

static CGFloat VCamNumber(id value, CGFloat fallback) {
    double number = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : fallback;
    return isfinite(number) ? number : fallback;
}

static void VCamStopVideoFramePumpLocked(void);
static void VCamStopVideoPlaybackLocked(void);

static BOOL VCamCameraIsActiveLocked(void) {
    return sLastCameraFrameAt > 0.0 && CACurrentMediaTime() - sLastCameraFrameAt <= 2.0;
}

static void VCamInvalidatePhotoCompositionsLocked(void) {
    sRenderRevision++;
    [sPhotoCompositions removeAllObjects];
}

static void VCamStopVideoFramePumpLocked(void) {
    if (sVideoFrameTimer) {
        dispatch_source_cancel(sVideoFrameTimer);
        sVideoFrameTimer = nil;
    }
}

// Pull decoded frames away from BWNodeOutput's real-time camera callback.
// The camera callback only consumes the newest cached pixel buffer; it never
// asks AVPlayer to decode or synchronize a frame itself.
static void VCamStartVideoFramePumpLocked(void) {
    if (sVideoFrameTimer || !sVideoPlayer || !sVideoOutput || !sEnabled) return;
    if (sVideoPlaybackPausedByUser || !VCamCameraIsActiveLocked()) return;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sVideoFrameQueue);
    if (!timer) return;
    sVideoFrameTimer = timer;
    NSUInteger generation = ++sVideoPumpGeneration;
    sVideoWaitSince = CACurrentMediaTime();
    sReportedVideoWait = NO;
    VCamSetRuntimeStatus(@"videoFramePump", @"starting");
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 30,
                              2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        @autoreleasepool {
        AVPlayer *player = nil;
        AVPlayerItemVideoOutput *output = nil;
        BOOL needsFirstFrame = NO;
        @synchronized (sLock) {
            if (!sVideoFrameTimer || generation != sVideoPumpGeneration || sCurrentMode != VCamModeVideo ||
                !sEnabled || sVideoPlaybackPausedByUser || !sVideoPlayer || !sVideoOutput) return;
            // mediaserverd can keep the player alive after Camera is dismissed.
            // Stop decoding while no camera frames are flowing; it will resume
            // automatically when the camera pipeline starts calling us again.
            if (!VCamCameraIsActiveLocked()) {
                [sVideoPlayer pause];
                sHasLoggedFirstVideoFrame = NO;
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                return;
            }
            player = sVideoPlayer;
            output = sVideoOutput;
            needsFirstFrame = sCurrentVideoBuffer == NULL;
        }

        AVPlayerItem *activeItem = player.currentItem;
        if (player.status == AVPlayerStatusFailed || activeItem.status == AVPlayerItemStatusFailed) {
            NSString *failureDetail = activeItem.error.localizedDescription ?: player.error.localizedDescription ?: @"AVPlayer reported a playback failure";
            @synchronized (sLock) {
                if (sVideoFrameTimer && generation == sVideoPumpGeneration && sVideoPlayer == player) {
                    NSString *failedPath = [sLoadedPath copy];
                    VCamStopVideoPlaybackLocked();
                    sCurrentMode = VCamModeNone;
                    // Keep this path marked as handled so a failing codec does not
                    // trigger an endless reload loop on every camera frame.
                    sLoadedPath = failedPath;
                    VCamSetRuntimeStatus(@"videoFramePump", @"player-failed");
                    VCamSetRuntimeStatus(@"videoPlayerError", failureDetail);
                    VCamSetRuntimeStatus(@"mediaState", @"video-player-failed");
                    VCamSetRuntimeStatus(@"mediaDetail", failureDetail);
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                }
            }
            return;
        }

        CFTimeInterval now = CACurrentMediaTime();
        CVPixelBufferRef nextBuffer = NULL;
        if (activeItem.status == AVPlayerItemStatusReadyToPlay) {
            CMTime itemTime = [output itemTimeForHostTime:now];
            if (!CMTIME_IS_NUMERIC(itemTime)) itemTime = activeItem.currentTime;
            if (CMTIME_IS_NUMERIC(itemTime) && [output hasNewPixelBufferForItemTime:itemTime]) {
                nextBuffer = [output copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
            }
            CMTime currentTime = activeItem.currentTime;
            if (!nextBuffer && needsFirstFrame && CMTIME_IS_NUMERIC(currentTime)) {
                nextBuffer = [output copyPixelBufferForItemTime:currentTime itemTimeForDisplay:NULL];
            }
        }
        if (!nextBuffer) {
            @synchronized (sLock) {
                if (sVideoFrameTimer && generation == sVideoPumpGeneration && sVideoPlayer == player &&
                    needsFirstFrame && !sReportedVideoWait &&
                    now - sVideoWaitSince >= 2.0) {
                    sReportedVideoWait = YES;
                    VCamSetRuntimeStatus(@"videoFramePump", @"waiting-for-first-frame");
                    NSString *reason = player.reasonForWaitingToPlay ?: @"no decoded image buffer yet";
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Waiting for first decoded video frame (%@)", reason]);
                }
            }
            return;
        }

        BOOL accepted = NO;
        @synchronized (sLock) {
            if (sVideoFrameTimer && generation == sVideoPumpGeneration && sCurrentMode == VCamModeVideo &&
                sEnabled && !sVideoPlaybackPausedByUser && sVideoPlayer == player && sVideoOutput == output) {
                CVPixelBufferRef previousBuffer = sCurrentVideoBuffer;
                sCurrentVideoBuffer = nextBuffer; // transfer the +1 reference returned by AVPlayerItemVideoOutput
                nextBuffer = NULL;
                if (previousBuffer) CVPixelBufferRelease(previousBuffer);
                accepted = YES;
            }
        }
        if (nextBuffer) CVPixelBufferRelease(nextBuffer);

        if (accepted) {
            @synchronized (sLock) {
                if (sVideoFrameTimer && generation == sVideoPumpGeneration && !sHasLoggedFirstVideoFrame && sCurrentVideoBuffer) {
                    sHasLoggedFirstVideoFrame = YES;
                    size_t width = CVPixelBufferGetWidth(sCurrentVideoBuffer);
                    size_t height = CVPixelBufferGetHeight(sCurrentVideoBuffer);
                    VCamSetRuntimeStatus(@"videoFramePump", @"active");
                    OSType pixelFormat = CVPixelBufferGetPixelFormatType(sCurrentVideoBuffer);
                    VCamSetRuntimeStatus(@"videoFrameSize", [NSString stringWithFormat:@"%zux%zu (0x%08x)", width, height, (unsigned int)pixelFormat]);
                    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                    VCamSetRuntimeStatus(@"mediaDetail", @"First video frame decoded");
                    VCamSetRuntimeStatus(@"videoPlayerError", nil);
                }
            }
        }
        }
    });
    dispatch_resume(timer);
}

static void VCamStopVideoPlaybackLocked(void) {
    VCamStopVideoFramePumpLocked();
    if (sVideoEndObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:sVideoEndObserver];
        sVideoEndObserver = nil;
    }
    [sVideoPlayer pause];
    [sVideoPlayer replaceCurrentItemWithPlayerItem:nil];
    sVideoPlayer = nil;
    sVideoOutput = nil;
    if (sCurrentVideoBuffer) {
        CVPixelBufferRelease(sCurrentVideoBuffer);
        sCurrentVideoBuffer = NULL;
    }
    sVideoPreferredTransform = CGAffineTransformIdentity;
    sHasLoggedFirstVideoFrame = NO;
    sVideoPlaybackPausedByUser = NO;
    VCamSetRuntimeStatus(@"videoFramePump", @"stopped");
}

static BOOL VCamDecodeImage(NSString *path, UIImage **imageOut) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!imageSource) {
        VCamSetRuntimeStatus(@"mediaState", @"image-open-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not open the selected photo from the shared media folder");
        return NO;
    }

    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(imageSource, 0, NULL));
    NSUInteger width = [properties[(NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    NSUInteger maxDimension = MAX(width, height);
    if (maxDimension == 0) maxDimension = 32768;

    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxDimension),
        (__bridge NSString *)kCGImageSourceShouldCache: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES
    };
    CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, (__bridge CFDictionaryRef)options);
    CFRelease(imageSource);
    if (!imageRef) {
        VCamSetRuntimeStatus(@"mediaState", @"image-decode-failed");
        VCamSetRuntimeStatus(@"mediaDetail", @"ImageIO could not decode the selected photo at its original pixel dimensions");
        return NO;
    }

    size_t decodedWidth = CGImageGetWidth(imageRef);
    size_t decodedHeight = CGImageGetHeight(imageRef);
    UIImage *image = [UIImage imageWithCGImage:imageRef scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(imageRef);
    if (imageOut) *imageOut = image;

    VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo decoded (%zux%zu, original pixel dimensions)", decodedWidth, decodedHeight]);
    return YES;
}

static BOOL VCamPrepareVideo(NSString *path,
                             AVPlayer **playerOut,
                             AVPlayerItemVideoOutput **outputOut,
                             id *observerOut,
                             CGAffineTransform *preferredTransformOut) {
    if (playerOut) *playerOut = nil;
    if (outputOut) *outputOut = nil;
    if (observerOut) *observerOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @NO }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *videoTrack = tracks.firstObject;
    if (!videoTrack) {
        VCamSetRuntimeStatus(@"mediaState", @"video-track-missing");
        VCamSetRuntimeStatus(@"mediaDetail", @"The selected file contains no readable video track");
        return NO;
    }

    NSDictionary *pixelAttributes = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    AVPlayerItemVideoOutput *videoOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:pixelAttributes];
    videoOutput.suppressesPlayerRendering = YES;
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    [item addOutput:videoOutput];
    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.volume = 0.0;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = NO;

    __weak AVPlayer *weakPlayer = player;
    id endObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                        object:item
                                                                         queue:nil
                                                                    usingBlock:^(NSNotification *notification) {
        AVPlayer *activePlayer = weakPlayer;
        if (!activePlayer || activePlayer.currentItem != notification.object) return;
        [activePlayer seekToTime:kCMTimeZero
                 toleranceBefore:kCMTimeZero
                  toleranceAfter:kCMTimeZero
               completionHandler:^(BOOL finished) {
            @synchronized (sLock) {
                if (finished && activePlayer == sVideoPlayer && sEnabled &&
                    !sVideoPlaybackPausedByUser && VCamCameraIsActiveLocked()) {
                    [activePlayer playImmediatelyAtRate:1.0];
                }
            }
        }];
    }];

    if (playerOut) *playerOut = player;
    if (outputOut) *outputOut = videoOutput;
    if (observerOut) *observerOut = endObserver;
    if (preferredTransformOut) *preferredTransformOut = videoTrack.preferredTransform;

    VCamSetRuntimeStatus(@"mediaState", @"video-starting");
    VCamSetRuntimeStatus(@"mediaDetail", @"Video opened; waiting for the first decoded frame");
    return YES;
}

static BOOL VCamOpenSelectedMediaForRead(NSString *path) {
    if (path.length == 0) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", @"The selected media path is empty");
        return NO;
    }

    // The selected media is copied by SpringBoard into /tmp/VCamMedia.
    // This intentionally uses the same direct filesystem access pattern as
    // the original working /tmp/test.png implementation, without sandbox tokens.
    errno = 0;
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (descriptor < 0) {
        int savedErrno = errno;
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaFileOpenErrno", @(savedErrno));
        VCamSetRuntimeStatus(@"mediaState", @"file-not-readable");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"open() failed (errno %d: %s); path %@", savedErrno, strerror(savedErrno), path]);
        return NO;
    }

    struct stat fileInfo;
    BOOL regularFile = fstat(descriptor, &fileInfo) == 0 && S_ISREG(fileInfo.st_mode);
    int statErrno = errno;
    close(descriptor);
    if (!regularFile) {
        VCamSetRuntimeStatus(@"mediaFileAccess", @"failed");
        VCamSetRuntimeStatus(@"mediaState", @"invalid-file");
        VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"The selected path is not a regular file (errno %d: %s)", statErrno, strerror(statErrno)]);
        return NO;
    }

    VCamSetRuntimeStatus(@"mediaFileAccess", @"readable");
    VCamSetRuntimeStatus(@"mediaFileOpenErrno", @0);
    VCamSetRuntimeStatus(@"mediaFileSize", @((unsigned long long)fileInfo.st_size));
    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"File readable by mediaserverd (%llu bytes)", (unsigned long long)fileInfo.st_size]);
    return YES;
}

static BOOL VCamDecodeMedia(NSString *path,
                            NSString *mediaType,
                            UIImage **imageOut,
                            AVPlayer **playerOut,
                            AVPlayerItemVideoOutput **videoOutputOut,
                            id *observerOut,
                            CGAffineTransform *preferredTransformOut) {
    if (imageOut) *imageOut = nil;
    if (playerOut) *playerOut = nil;
    if (videoOutputOut) *videoOutputOut = nil;
    if (observerOut) *observerOut = nil;
    if (preferredTransformOut) *preferredTransformOut = CGAffineTransformIdentity;

    if (!VCamOpenSelectedMediaForRead(path)) return NO;

    NSString *extension = path.pathExtension.lowercaseString;
    NSSet *videoExtensions = [NSSet setWithArray:@[@"mp4", @"mov", @"m4v", @"3gp", @"3g2", @"avi", @"mts", @"m2ts", @"qt"]];
    if ([mediaType isEqualToString:@"video"] || [videoExtensions containsObject:extension]) {
        return VCamPrepareVideo(path, playerOut, videoOutputOut, observerOut, preferredTransformOut);
    }
    return VCamDecodeImage(path, imageOut);
}

static void VCamRefreshReplacementMedia(void) {
    id enabledValue = VCamCopySetting(VCamEnabledKey);
    CGFloat offsetX = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetXKey), 0.0)));
    CGFloat offsetY = MAX(-1.0, MIN(1.0, VCamNumber(VCamCopySetting(VCamOffsetYKey), 0.0)));
    CGFloat zoom = MAX(0.1, MIN(10.0, VCamNumber(VCamCopySetting(VCamZoomKey), 1.0)));
    NSInteger rotation = (NSInteger)fmod(VCamNumber(VCamCopySetting(VCamRotationKey), 0.0), 360.0);
    BOOL videoPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];
    id pathValue = VCamCopySetting(VCamMediaPathKey);
    NSString *observedPath = [pathValue isKindOfClass:NSString.class] ? pathValue : nil;
    NSString *observedType = VCamCopySetting(VCamMediaTypeKey);

    NSString *newPath = nil;
    NSUInteger generation = 0;

    @synchronized (sLock) {
        // A transient settings read must preserve the last confirmed state.
        BOOL wasEnabled = sEnabled;
        if (enabledValue) sEnabled = [enabledValue boolValue];
        if (wasEnabled != sEnabled) sHasLoggedFirstRender = NO;
        if (sOffsetX != offsetX || sOffsetY != offsetY || sZoom != zoom || sRotation != rotation) {
            sOffsetX = offsetX;
            sOffsetY = offsetY;
            sZoom = zoom;
            sRotation = rotation;
            VCamInvalidatePhotoCompositionsLocked();
        }
        VCamSetRuntimeStatus(@"replacementEnabled", @(sEnabled));
        VCamSetRuntimeStatus(@"mediaSelectionReceived", @(observedPath.length > 0));
        VCamSetRuntimeStatus(@"mediaSelectionTransport", @"Darwin Notify");
        VCamSetRuntimeStatus(@"mediaSelectionFilename", observedPath.lastPathComponent ?: @"");
        VCamSetRuntimeStatus(@"mediaSelectionType", observedType ?: @"unknown");

        if (!sEnabled) {
            if (sCurrentMode == VCamModeVideo && sVideoFrameTimer) {
                [sVideoPlayer pause];
                VCamStopVideoFramePumpLocked();
                VCamSetRuntimeStatus(@"videoFramePump", @"paused-replacement-disabled");
            }
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"disabled");
            VCamSetRuntimeStatus(@"mediaDetail", @"Replacement is turned off");
            return;
        }
        if (observedPath.length == 0) {
            VCamSetRuntimeStatus(@"replacementRendered", @NO);
            VCamSetRuntimeStatus(@"mediaState", @"no-selection");
            VCamSetRuntimeStatus(@"mediaDetail", @"mediaserverd has not received a selected media path from SpringBoard");
            return;
        }
        newPath = observedPath;
        if ([newPath isEqualToString:sLoadedPath]) {
            if (!wasEnabled && sCurrentMode == VCamModeImage) {
                VCamSetRuntimeStatus(@"mediaState", @"loaded-image");
                VCamSetRuntimeStatus(@"mediaDetail", @"Photo ready");
            }
            if (sCurrentMode == VCamModeVideo && sVideoPlayer) {
                if (!wasEnabled && sCurrentVideoBuffer) {
                    VCamSetRuntimeStatus(@"mediaState", @"loaded-video");
                    VCamSetRuntimeStatus(@"mediaDetail", @"Video frame available");
                }
                if (videoPaused) {
                    if (!sVideoPlaybackPausedByUser) {
                        sVideoPlaybackPausedByUser = YES;
                        [sVideoPlayer pause];
                        VCamStopVideoFramePumpLocked();
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    }
                } else {
                    sVideoPlaybackPausedByUser = NO;
                    if (VCamCameraIsActiveLocked() && !sVideoFrameTimer) {
                        [sVideoPlayer playImmediatelyAtRate:1.0];
                        VCamStartVideoFramePumpLocked();
                    }
                }
            }
            return;
        }
        if (sIsLoading && [newPath isEqualToString:sRequestedPath]) return;
        if (sNextLoadRetryTime > CACurrentMediaTime() && [newPath isEqualToString:sRequestedPath]) return;

        sLoadGeneration++;
        generation = sLoadGeneration;
        if (sRequestedPath && ![newPath isEqualToString:sRequestedPath]) {
            sLoadFailureCount = 0;
        }
        sRequestedPath = [newPath copy];
        sLoadedPath = nil;
        sNextLoadRetryTime = 0.0;
        sIsLoading = YES;
        sCurrentMode = VCamModeNone;
        sReplacementImage = nil;
        VCamInvalidatePhotoCompositionsLocked();
        VCamStopVideoPlaybackLocked();
        sHasLoggedFirstRender = NO;
        sLastRenderErrorAt = 0.0;
        VCamSetRuntimeStatus(@"replacementRendered", @NO);
        VCamSetRuntimeStatus(@"replacementRenderedAt", nil);
        VCamSetRuntimeStatus(@"renderError", nil);
        VCamSetRuntimeStatus(@"mediaState", @"loading");
        VCamSetRuntimeStatus(@"mediaDetail", @"Opening selected media in the camera service");
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            UIImage *image = nil;
            AVPlayer *player = nil;
            AVPlayerItemVideoOutput *videoOutput = nil;
            id endObserver = nil;
            CGAffineTransform preferredTransform = CGAffineTransformIdentity;
            BOOL success = VCamDecodeMedia(newPath, observedType, &image, &player, &videoOutput, &endObserver, &preferredTransform);
            if (success) VCamPrepareRenderContext();
            CIImage *photo = image.CGImage ? [CIImage imageWithCGImage:image.CGImage] : nil;
            BOOL startPaused = [VCamCopySetting(VCamVideoPausedKey) boolValue];

            @synchronized (sLock) {
                if (generation != sLoadGeneration) {
                    [player pause];
                    if (endObserver) [[NSNotificationCenter defaultCenter] removeObserver:endObserver];
                    return;
                }
                sIsLoading = NO;
                if (!success) {
                    sLoadedPath = nil;
                    sRequestedPath = [newPath copy];
                    sLoadFailureCount++;
                    CFTimeInterval retryDelay = MIN(30.0, 3.0 * (double)sLoadFailureCount);
                    sNextLoadRetryTime = CACurrentMediaTime() + retryDelay;
                    VCamSetRuntimeStatus(@"mediaRetryCount", @(sLoadFailureCount));
                    VCamSetRuntimeStatus(@"mediaRetryAfterSeconds", @(retryDelay));
                    VCamSetRuntimeStatus(@"mediaState", @"load-failed");
                    VCamSetRuntimeStatus(@"replacementRendered", @NO);
                    sCurrentMode = VCamModeNone;
                    sReplacementImage = nil;
                    VCamStopVideoPlaybackLocked();
                    return;
                }
                sLoadedPath = [newPath copy];
                sRequestedPath = nil;
                sLoadFailureCount = 0;
                sNextLoadRetryTime = 0.0;
                VCamSetRuntimeStatus(@"mediaRetryCount", @0);
                if (image) {
                    sReplacementImage = photo;
                    sCurrentMode = VCamModeImage;
                    VCamSetRuntimeStatus(@"mediaDetail", [NSString stringWithFormat:@"Photo ready (%zux%zu)", CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage)]);
                } else {
                    sVideoPlayer = player;
                    sVideoOutput = videoOutput;
                    sVideoEndObserver = endObserver;
                    sVideoPreferredTransform = preferredTransform;
                    sCurrentMode = VCamModeVideo;
                    sReplacementImage = nil;
                    sVideoPlaybackPausedByUser = startPaused;
                    if (sEnabled && !sVideoPlaybackPausedByUser && VCamCameraIsActiveLocked()) {
                        [sVideoPlayer playImmediatelyAtRate:1.0];
                        VCamStartVideoFramePumpLocked();
                    } else if (sVideoPlaybackPausedByUser) {
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-by-user");
                    } else {
                        VCamSetRuntimeStatus(@"videoFramePump", @"paused-camera-idle");
                    }
                }
            }
        }
    });
}

static void VCamScheduleSettingsRefresh(void) {
    @synchronized (sLock) {
        if (sSettingsRefreshPending) return;
        sSettingsRefreshPending = YES;
    }
    dispatch_async(sSettingsQueue, ^{
        @synchronized (sLock) {
            sSettingsRefreshPending = NO;
        }
        VCamRefreshReplacementMedia();
    });
}

void VCamStartReplacementMedia(void) {
    VCamEnsureState();
    VCamObserveMediaSettings(sSettingsQueue, ^{
        VCamScheduleSettingsRefresh();
    });
    VCamScheduleSettingsRefresh();
}

void VCamNoteCameraFrame(void) {
    CFTimeInterval now = CACurrentMediaTime();
    BOOL poll = NO;
    @synchronized (sLock) {
        sLastCameraFrameAt = now;
        if (now >= sNextSettingsPollAt) {
            sNextSettingsPollAt = now + 0.25;
            poll = YES;
        }
    }
    if (poll) VCamScheduleSettingsRefresh();
}

static CIImage *VCamComposeFrame(CIImage *source, CGRect targetRect, CGFloat offsetX,
                                CGFloat offsetY, CGFloat zoom, NSInteger rotation) {
    CGRect sourceExtent = source.extent;
    if (CGRectIsEmpty(sourceExtent) || CGRectIsInfinite(sourceExtent)) return nil;

    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceExtent.origin.x,
                                                                                -sourceExtent.origin.y)];
    CGFloat radians = ((CGFloat)rotation) * (CGFloat)M_PI / 180.0;
    if (rotation != 0) {
        source = [source imageByApplyingTransform:CGAffineTransformMakeRotation(radians)];
    }

    CGRect rotatedExtent = source.extent;
    CGFloat width = targetRect.size.width;
    CGFloat height = targetRect.size.height;
    CGFloat fitScale = MAX(width / MAX(rotatedExtent.size.width, 1.0),
                           height / MAX(rotatedExtent.size.height, 1.0));
    CGFloat scale = fitScale * zoom;
    source = [source imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = source.extent;

    CGFloat translateX = (width - scaledExtent.size.width) / 2.0 - scaledExtent.origin.x;
    CGFloat translateY = (height - scaledExtent.size.height) / 2.0 - scaledExtent.origin.y;
    // Offsets use UIKit screen coordinates. Invert Y for Core Image.
    translateX += offsetX * width;
    translateY -= offsetY * height;
    source = [source imageByApplyingTransform:CGAffineTransformMakeTranslation(translateX, translateY)];

    CIImage *background = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
                          imageByCroppingToRect:targetRect];
    return [[source imageByCompositingOverImage:background] imageByCroppingToRect:targetRect];
}

void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer) {
    if (!targetBuffer) return;
    size_t width = CVPixelBufferGetWidth(targetBuffer);
    size_t height = CVPixelBufferGetHeight(targetBuffer);
    if (!width || !height) return;
    CGRect targetRect = CGRectMake(0, 0, width, height);
    NSValue *sizeKey = nil;
    CIImage *photo = nil;
    CIImage *composition = nil;
    CVPixelBufferRef videoBuffer = NULL;
    CGAffineTransform videoTransform = CGAffineTransformIdentity;
    CGFloat offsetX = 0.0, offsetY = 0.0, zoom = 1.0;
    NSInteger rotation = 0;
    NSUInteger revision = 0;

    @synchronized (sLock) {
        if (!sEnabled || sCurrentMode == VCamModeNone) return;
        if (sCurrentMode == VCamModeImage) {
            photo = sReplacementImage;
            sizeKey = [NSValue valueWithCGSize:targetRect.size];
            composition = sPhotoCompositions[sizeKey];
        } else if (sCurrentVideoBuffer) {
            videoBuffer = CVPixelBufferRetain(sCurrentVideoBuffer);
            videoTransform = sVideoPreferredTransform;
        }
        offsetX = sOffsetX;
        offsetY = sOffsetY;
        zoom = sZoom;
        rotation = sRotation;
        revision = sRenderRevision;
    }

    @try {
        if (!composition) {
            CIImage *source = photo;
            if (videoBuffer) {
                source = [CIImage imageWithCVPixelBuffer:videoBuffer];
                if (!CGAffineTransformIsIdentity(videoTransform)) {
                    source = [source imageByApplyingTransform:videoTransform];
                }
            }
            if (!source) return;
            composition = VCamComposeFrame(source, targetRect, offsetX, offsetY, zoom, rotation);
            if (!composition) return;
            if (photo) {
                // Reuse static photo pixels across preview and recording frames.
                composition = [composition imageByInsertingIntermediate:YES];
                @synchronized (sLock) {
                    if (revision == sRenderRevision) {
                        if (sPhotoCompositions.count >= 3) [sPhotoCompositions removeAllObjects];
                        sPhotoCompositions[sizeKey] = composition;
                    }
                }
            }
        }

        [sRenderContext render:composition toCVPixelBuffer:targetBuffer bounds:targetRect colorSpace:sRenderColorSpace];
        @synchronized (sLock) {
            if (revision == sRenderRevision && !sHasLoggedFirstRender) {
                sHasLoggedFirstRender = YES;
                VCamSetRuntimeStatus(@"replacementRendered", @YES);
                VCamSetRuntimeStatus(@"replacementRenderedAt", [NSDate date]);
                VCamSetRuntimeStatus(@"renderedFrameSize", [NSString stringWithFormat:@"%zux%zu (0x%08x)",
                    width, height, (unsigned int)CVPixelBufferGetPixelFormatType(targetBuffer)]);
            }
        }
    } @catch (NSException *exception) {
        CFTimeInterval now = CACurrentMediaTime();
        @synchronized (sLock) {
            if (now - sLastRenderErrorAt >= 2.0 || sLastRenderErrorAt == 0.0) {
                sLastRenderErrorAt = now;
                VCamSetRuntimeStatus(@"renderError", [NSString stringWithFormat:@"%zux%zu (0x%08x): %@",
                    width, height, (unsigned int)CVPixelBufferGetPixelFormatType(targetBuffer),
                    exception.reason ?: @"Unknown render exception"]);
            }
        }
    } @finally {
        if (videoBuffer) CVPixelBufferRelease(videoBuffer);
    }
}
