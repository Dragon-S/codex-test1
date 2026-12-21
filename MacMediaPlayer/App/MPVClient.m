#define GL_SILENCE_DEPRECATION
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import "MPVClient.h"
#import "PlaybackCanvasView.h"
#import "MPVVideoRenderer.h"
#import <stdatomic.h>

static NSString * const MPVHardwareDecoder = @"videotoolbox";

static void MPVFinishShutdown(mpv_handle *handle, MPVVideoRenderer *renderer, BOOL firstAttempt) {
    if (!renderer || [renderer shutdown]) {
        mpv_terminate_destroy(handle);
        return;
    }
    // 上下文暂时无法绑定时先停播。保留句柄和回调目标，直到能在原上下文中安全释放。
    if (firstAttempt) {
        const char *stop[] = { "stop", NULL };
        mpv_command_async(handle, 0, stop);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
        MPVFinishShutdown(handle, renderer, NO);
    });
}

typedef struct {
    double position;
    uint64_t loadID;
    BOOL exists;
} MPVPendingSeek;

static BOOL MPVFileIsReadable(NSURL *url) {
    NSError *error = nil;
    NSFileHandle *fileHandle = [NSFileHandle fileHandleForReadingFromURL:url error:&error];
    if (fileHandle == nil) {
        return NO;
    }
    [fileHandle closeAndReturnError:nil];
    return YES;
}

@implementation MPVClientTrack

- (instancetype)initWithIdentifier:(NSUUID *)identifier
                      languageCode:(NSString *)languageCode
                              title:(NSString *)title
                            ordinal:(NSInteger)ordinal
                          isDefault:(BOOL)isDefault
                            isForced:(BOOL)isForced {
    self = [super init];
    if (self != nil) {
        _identifier = identifier;
        _languageCode = [languageCode copy];
        _title = [title copy];
        _ordinal = ordinal;
        _defaultTrack = isDefault;
        _forced = isForced;
    }
    return self;
}

@end

@implementation MPVClientScreenshotCapture

- (instancetype)initWithSucceeded:(BOOL)succeeded
                            loadID:(uint64_t)loadID
                          position:(NSNumber *)position
             monotonicMilliseconds:(double)monotonicMilliseconds {
    self = [super init];
    if (self != nil) {
        _succeeded = succeeded && position != nil;
        _loadID = loadID;
        _position = position;
        _monotonicMilliseconds = monotonicMilliseconds;
    }
    return self;
}

@end

@implementation MPVClientMediaPresentation

- (instancetype)initWithKind:(MPVClientMediaKind)kind
                        title:(NSString *)title
                       artist:(NSString *)artist
                        album:(NSString *)album
                   hasArtwork:(BOOL)hasArtwork
                   pixelWidth:(NSInteger)pixelWidth
                  pixelHeight:(NSInteger)pixelHeight {
    self = [super init];
    if (self != nil) {
        _kind = kind;
        _title = [title copy];
        _artist = [artist copy];
        _album = [album copy];
        _hasArtwork = hasArtwork;
        _pixelWidth = pixelWidth;
        _pixelHeight = pixelHeight;
    }
    return self;
}

@end

@interface MPVClientQualificationEvent ()

@property (nonatomic, readwrite, nullable) NSNumber *seekTargetSeconds;
@property (nonatomic, readwrite, nullable) NSNumber *videoToolboxActive;

- (instancetype)initWithKind:(MPVClientQualificationEventKind)kind
                       loadID:(uint64_t)loadID
        monotonicMilliseconds:(double)monotonicMilliseconds
                     position:(double)position
         decoderDroppedFrames:(int64_t)decoderDroppedFrames
          outputDroppedFrames:(int64_t)outputDroppedFrames
               mistimedFrames:(int64_t)mistimedFrames
                avSyncSeconds:(double)avSyncSeconds;

@end


@implementation MPVClientQualificationEvent

- (instancetype)initWithKind:(MPVClientQualificationEventKind)kind
                       loadID:(uint64_t)loadID
        monotonicMilliseconds:(double)monotonicMilliseconds
                     position:(double)position
         decoderDroppedFrames:(int64_t)decoderDroppedFrames
          outputDroppedFrames:(int64_t)outputDroppedFrames
               mistimedFrames:(int64_t)mistimedFrames
                avSyncSeconds:(double)avSyncSeconds {
    self = [super init];
    if (self != nil) {
        _kind = kind;
        _loadID = loadID;
        _monotonicMilliseconds = monotonicMilliseconds;
        _position = position;
        _decoderDroppedFrames = decoderDroppedFrames;
        _outputDroppedFrames = outputDroppedFrames;
        _mistimedFrames = mistimedFrames;
        _avSyncSeconds = avSyncSeconds;
    }
    return self;
}

@end

@interface MPVClient () {
    mpv_handle *_handle;
    dispatch_queue_t _queue;
    dispatch_source_t _eventTimer;
    BOOL _hasLoadedFile;
    uint64_t _requestedLoadID;
    uint64_t _eventLoadID;
    NSMutableArray<NSNumber *> *_pendingLoadIDs;
    NSMutableDictionary<NSNumber *, NSNumber *> *_loadIDsByPlaylistEntryID;
    NSMutableDictionary<NSNumber *, NSNumber *> *_hardwareDecodingByLoadID;
    NSMutableSet<NSNumber *> *_reportedHardwareFallbackLoadIDs;
    NSMutableDictionary<NSUUID *, NSNumber *> *_audioTrackIDs;
    NSMutableDictionary<NSUUID *, NSNumber *> *_subtitleTrackIDs;
    NSMutableDictionary<NSNumber *, NSUUID *> *_audioIdentifiers;
    NSMutableDictionary<NSNumber *, NSUUID *> *_subtitleIdentifiers;
    MPVVideoRenderer *_videoRenderer;
    __weak NSOpenGLView *_videoView;
    double _position;
    double _duration;
    MPVPendingSeek _pendingSeek;
    CFAbsoluteTime _lastTimelineReportTime;
    BOOL _forceNextPositionReport;
    BOOL _paused;
    double _playbackRate;
    double _playerVolume;
    BOOL _muted;
    uint64_t _qualificationFirstFrameLoadID;
    dispatch_group_t _subtitleSelection;
    double _subtitleSelectionTime;
    double _lastSwapTime;
    CFAbsoluteTime _lastQualificationSampleTime;
    atomic_bool _shuttingDown;
}
@end

@implementation MPVClient

- (instancetype)initWithVideoView:(NSView *)videoView {
    return [self initWithVideoView:videoView audioOutputFile:nil];
}

- (instancetype)initWithVideoView:(NSView *)videoView audioOutputFile:(NSURL * _Nullable)audioOutputFile {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    atomic_init(&_shuttingDown, false);

    if (![videoView isKindOfClass:NSOpenGLView.class]) {
        return self;
    }
    _queue = dispatch_queue_create("com.dragon-s.MacMediaPlayer.libmpv", DISPATCH_QUEUE_SERIAL);
    _pendingLoadIDs = [NSMutableArray array];
    _loadIDsByPlaylistEntryID = [NSMutableDictionary dictionary];
    _hardwareDecodingByLoadID = [NSMutableDictionary dictionary];
    _reportedHardwareFallbackLoadIDs = [NSMutableSet set];
    _audioTrackIDs = [NSMutableDictionary dictionary];
    _subtitleTrackIDs = [NSMutableDictionary dictionary];
    _audioIdentifiers = [NSMutableDictionary dictionary];
    _subtitleIdentifiers = [NSMutableDictionary dictionary];
    _videoView = (NSOpenGLView *)videoView;
    _handle = mpv_create();
    if (_handle == NULL) {
        return self;
    }

    mpv_set_option_string(_handle, "config", "no");
    mpv_set_option_string(_handle, "terminal", "no");
    mpv_set_option_string(_handle, "hwdec", MPVHardwareDecoder.UTF8String);
    mpv_set_option_string(_handle, "hwdec-software-fallback", "no");
    // 自然结束必须送出结束事件，由播放协调层决定推进、重复或停止。
    mpv_set_option_string(_handle, "keep-open", "no");
    mpv_set_option_string(_handle, "vo", "libmpv");
    mpv_set_option_string(_handle, "audio-display", "embedded-first");
    // 整数输出会把 12.5% 及以下的音量增益舍入为零，改用浮点保留小信号。
    mpv_set_option_string(_handle, "audio-format", "float");

    if (audioOutputFile != nil &&
        (!audioOutputFile.isFileURL ||
         mpv_set_option_string(_handle, "ao", "pcm") < 0 ||
         mpv_set_option_string(_handle, "ao-pcm-file", audioOutputFile.fileSystemRepresentation) < 0)) {
        mpv_terminate_destroy(_handle);
        _handle = NULL;
        return self;
    }

    int result = mpv_initialize(_handle);
    if (result < 0) {
        mpv_terminate_destroy(_handle);
        _handle = NULL;
        return self;
    }

    __weak MPVClient *weakSelf = self;
    _videoRenderer = [[MPVVideoRenderer alloc] initWithHandle:_handle view:_videoView didPresentAt:^(double time) {
        [weakSelf didPresentFrameAt:time];
    }];
    if (!_videoRenderer) {
        mpv_terminate_destroy(_handle);
        _handle = NULL;
        return self;
    }

    mpv_observe_property(_handle, 1, "pause", MPV_FORMAT_FLAG);
    mpv_observe_property(_handle, 2, "time-pos", MPV_FORMAT_DOUBLE);
    mpv_observe_property(_handle, 3, "duration", MPV_FORMAT_DOUBLE);
    mpv_observe_property(_handle, 4, "speed", MPV_FORMAT_DOUBLE);
    mpv_observe_property(_handle, 5, "volume", MPV_FORMAT_DOUBLE);
    mpv_observe_property(_handle, 6, "mute", MPV_FORMAT_FLAG);
    _playbackRate = 1;
    _playerVolume = 1;
    _muted = NO;
    [self startEventTimer];
    return self;
}

- (void)dealloc {
    [self shutdown];
}

- (void)loadURL:(NSURL *)url loadID:(uint64_t)loadID {
    [self performLoadURL:url loadID:loadID hardwareDecoding:YES];
}

- (void)loadURLUsingSoftwareDecoding:(NSURL *)url loadID:(uint64_t)loadID {
    [self performLoadURL:url loadID:loadID hardwareDecoding:NO];
}

- (void)play {
    [self performCommand:@[ @"set", @"pause", @"no" ]];
}

- (void)pause {
    [self performCommand:@[ @"set", @"pause", @"yes" ]];
}

- (void)stop {
    [self performCommand:@[ @"stop" ]];
}

- (void)seekTo:(double)position {
    double clampedPosition = MAX(0, position);
    dispatch_async(_queue, ^{
        if (self->_handle == NULL) {
            [self reportFailure:MPVClientFailureEngineUnavailable loadID:self->_requestedLoadID];
            return;
        }
        uint64_t loadID = self->_requestedLoadID;
        if (!self->_hasLoadedFile || self->_eventLoadID != loadID) {
            self->_pendingSeek = (MPVPendingSeek) {
                .position = clampedPosition,
                .loadID = loadID,
                .exists = YES,
            };
            return;
        }
        [self performSeekToPosition:clampedPosition loadID:loadID];
    });
}

- (void)setPlaybackRate:(double)rate {
    NSString *value = [NSString stringWithFormat:@"%.6f", MIN(MAX(rate, 0.25), 4.0)];
    [self performCommand:@[ @"set", @"speed", value ]];
}

- (void)setPlayerVolume:(double)volume {
    NSString *value = [NSString stringWithFormat:@"%.3f", MIN(MAX(volume, 0), 1) * 100];
    [self performCommand:@[ @"set", @"volume", value ]];
}

- (void)setMuted:(BOOL)muted {
    [self performCommand:@[ @"set", @"mute", muted ? @"yes" : @"no" ]];
}

- (void)selectAudioTrack:(NSUUID *)identifier completion:(void (^)(BOOL))completion {
    dispatch_async(_queue, ^{
        NSNumber *rawID = self->_audioTrackIDs[identifier];
        BOOL success = rawID != nil && [self setTrackProperty:@"aid" rawID:rawID];
        completion(success);
    });
}

- (void)selectSubtitleTrack:(NSUUID *)identifier completion:(void (^)(BOOL))completion {
    dispatch_async(_queue, ^{
        self->_subtitleSelection = nil;
        if (identifier == nil) {
            completion(self->_handle && mpv_set_property_string(self->_handle, "sid", "no") >= 0);
            return;
        }
        NSNumber *rawID = self->_subtitleTrackIDs[identifier];
        BOOL success = rawID != nil && [self setTrackProperty:@"sid" rawID:rawID];
        if (success) {
            self->_subtitleSelectionTime = NSProcessInfo.processInfo.systemUptime;
            self->_subtitleSelection = dispatch_group_create();
            [self schedulePausedSubtitleRefreshIfNeeded];
        }
        completion(success);
    });
}

- (void)schedulePausedSubtitleRefreshIfNeeded {
    if (![self flagProperty:@"pause"] || ![self hasSelectedVideo] || ![self flagProperty:@"seekable"]
        || [self flagProperty:@"current-tracks/video/image"] || [self flagProperty:@"current-tracks/sub/external"]) {
        return;
    }
    NSString *codec = [self stringProperty:@"current-tracks/sub/codec"].lowercaseString;
    BOOL onlyIfMissing = [codec isEqualToString:@"mov_text"] || [codec isEqualToString:@"subrip"]
        || [codec isEqualToString:@"hdmv_pgs_subtitle"];
    if (!onlyIfMissing && ![codec isEqualToString:@"ass"] && ![codec isEqualToString:@"ssa"]) {
        return;
    }
    dispatch_group_enter(_subtitleSelection);
    [self refreshPausedSubtitle:_subtitleSelection loadID:_eventLoadID onlyIfMissing:onlyIfMissing];
}

- (void)refreshPausedSubtitle:(dispatch_group_t)selection
                       loadID:(uint64_t)loadID
                onlyIfMissing:(BOOL)onlyIfMissing {
    // 先等首轮回读。文字和图形字幕均能报告当前字幕起点，PGS 没有可供检查的文字。
    // ASS 和 SSA 可能还有尚未载入的重叠层，需在原位补读。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), _queue, ^{
        if (self->_subtitleSelection == selection && self->_eventLoadID == loadID
            && self->_requestedLoadID == loadID && self->_handle && self->_hasLoadedFile
            && !atomic_load_explicit(&self->_shuttingDown, memory_order_acquire)
            && [self flagProperty:@"pause"] && ![self flagProperty:@"eof-reached"]) {
            if ([self flagProperty:@"seeking"]) {
                // 只等待早于选轨的定位。后续定位、关字幕或换片会立即使本次选轨失效。
                if (NSProcessInfo.processInfo.systemUptime - self->_subtitleSelectionTime < 2) {
                    [self refreshPausedSubtitle:selection loadID:loadID onlyIfMissing:onlyIfMissing];
                    return;
                }
                self->_subtitleSelection = nil;
            } else if (!onlyIfMissing || !isfinite([self doubleProperty:@"sub-start" fallback:NAN])) {
                self->_subtitleSelectionTime = NSProcessInfo.processInfo.systemUptime;
                if ([self executeCommand:@[ @"seek", @"0", @"relative+exact" ]] < 0) {
                    self->_subtitleSelection = nil;
                }
            }
        }
        dispatch_group_leave(selection);
    });
}

- (void)captureScreenshotToURL:(NSURL *)url
              forSubtitleTrack:(NSUUID *)identifier
                    completion:(void (^)(MPVClientScreenshotCapture *))completion {
    dispatch_async(_queue, ^{
        uint64_t loadID = self->_eventLoadID;
        dispatch_group_t selection = self->_subtitleSelection;
        if (!selection) {
            [self saveFrame:nil toURL:url forSubtitleTrack:identifier loadID:loadID
                   readTime:NSProcessInfo.processInfo.systemUptime completion:completion];
            return;
        }
        // 有补读时，在新定位发出后才安排截图。用户的选轨操作无需等待取证。
        dispatch_group_notify(selection, self->_queue, ^{
            double selectedAt = self->_subtitleSelectionTime;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                PlaybackCanvasView *canvas = (PlaybackCanvasView *)self->_videoView;
                __block double readTime = NSProcessInfo.processInfo.systemUptime;
                __block double swapTime = 0;
                NSBitmapImageRep *frame = [canvas isKindOfClass:PlaybackCanvasView.class]
                    ? [canvas presentedFrameForQualificationAtRead:^(double time) {
                        // 绘制和读取共用上下文锁，两个时间戳对应同一张已显示的画面。
                        readTime = time;
                        swapTime = self->_lastSwapTime;
                    }] : nil;
                dispatch_async(self->_queue, ^{
                    BOOL current = selection == self->_subtitleSelection && self->_handle
                        && ![self flagProperty:@"seeking"] && swapTime > selectedAt && swapTime <= readTime;
                    [self saveFrame:current ? frame : nil toURL:url forSubtitleTrack:identifier
                             loadID:loadID readTime:readTime completion:completion];
                });
            });
        });
    });
}

- (void)saveFrame:(NSBitmapImageRep *)frame
            toURL:(NSURL *)url
 forSubtitleTrack:(NSUUID *)identifier
           loadID:(uint64_t)loadID
         readTime:(double)readTime
       completion:(void (^)(MPVClientScreenshotCapture *))completion {
    // 等待期间可能已换片、停止或切轨。只写入仍可关联到原字幕和播放位置的画面。
    NSNumber *track = _subtitleTrackIDs[identifier];
    BOOL selected = _handle && _hasLoadedFile && _eventLoadID == loadID && _requestedLoadID == loadID
        && track && [self integerProperty:@"sid" fallback:-1] == track.longLongValue;
    double position = selected ? [self doubleProperty:@"time-pos" fallback:NAN] : NAN;
    // 同时限制读取像素、跨队列调度及查询播放位置的总耗时。
    if (!frame || !isfinite(position) || NSProcessInfo.processInfo.systemUptime - readTime > 0.050) {
        completion([[MPVClientScreenshotCapture alloc]
            initWithSucceeded:NO loadID:loadID position:nil monotonicMilliseconds:readTime * 1000]);
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *png = [frame representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        BOOL saved = [png writeToURL:url options:NSDataWritingWithoutOverwriting error:nil];
        completion([[MPVClientScreenshotCapture alloc]
            initWithSucceeded:saved loadID:loadID position:@(position) monotonicMilliseconds:readTime * 1000]);
    });
}

- (void)loadExternalSubtitleURL:(NSURL *)url completion:(void (^)(MPVClientExternalSubtitleResult, NSUUID *))completion {
    dispatch_async(_queue, ^{
        if (!MPVFileIsReadable(url)) {
            completion(MPVClientExternalSubtitleResultMissing, nil);
            return;
        }
        self->_subtitleSelection = nil;
        int result = [self executeCommand:@[ @"sub-add", url.path, @"select" ]];
        if (result < 0) {
            completion(MPVClientExternalSubtitleResultDamaged, nil);
            return;
        }
        int64_t selectedID = 0;
        if (mpv_get_property(self->_handle, "sid", MPV_FORMAT_INT64, &selectedID) < 0) {
            completion(MPVClientExternalSubtitleResultDamaged, nil);
            return;
        }
        NSNumber *rawKey = @(selectedID);
        NSUUID *identifier = self->_subtitleIdentifiers[rawKey] ?: [NSUUID UUID];
        self->_subtitleIdentifiers[rawKey] = identifier;
        self->_subtitleTrackIDs[identifier] = rawKey;
        completion(MPVClientExternalSubtitleResultLoaded, identifier);
    });
}

- (void)shutdown {
    atomic_store_explicit(&_shuttingDown, true, memory_order_release);
    if (_handle == NULL && _eventTimer == nil) {
        return;
    }
    dispatch_sync(_queue, ^{
        if (self->_eventTimer != nil) {
            dispatch_source_set_event_handler(self->_eventTimer, ^{});
            dispatch_source_cancel(self->_eventTimer);
            self->_eventTimer = nil;
        }
        if (self->_handle != NULL) {
            MPVFinishShutdown(self->_handle, self->_videoRenderer, YES);
            self->_videoRenderer = nil;
            self->_handle = NULL;
        }
    });
}

- (void)didPresentFrameAt:(double)swapTime {
    _lastSwapTime = swapTime;
    dispatch_async(_queue, ^{
        if (self->_hasLoadedFile && self->_qualificationFirstFrameLoadID == self->_eventLoadID) {
            self->_qualificationFirstFrameLoadID = 0;
            [self reportQualificationEvent:MPVClientQualificationEventKindFirstFrameRendered
                                    loadID:self->_eventLoadID];
        }
    });
}

- (void)performLoadURL:(NSURL *)url
                loadID:(uint64_t)loadID
      hardwareDecoding:(BOOL)hardwareDecoding {
    dispatch_async(_queue, ^{
        self->_subtitleSelection = nil;
        self->_requestedLoadID = loadID;
        self->_pendingSeek = (MPVPendingSeek) { 0 };
        self->_qualificationFirstFrameLoadID = loadID;
        self->_lastQualificationSampleTime = 0;
        [self reportQualificationEvent:MPVClientQualificationEventKindLoadRequested
                                loadID:loadID];
        self->_hardwareDecodingByLoadID[@(loadID)] = @(hardwareDecoding);
        if (!MPVFileIsReadable(url)) {
            [self reportState:MPVClientPlaybackStateLoading loadID:loadID];
            [self reportFailure:MPVClientFailureUnreadable loadID:loadID];
            [self->_hardwareDecodingByLoadID removeObjectForKey:@(loadID)];
            return;
        }
        if (self->_handle == NULL) {
            [self reportFailure:MPVClientFailureEngineUnavailable loadID:loadID];
            return;
        }

        // 软件解码预留约一帧（30 fps）的绘制时间，libmpv 仍等到目标时刻才允许换帧。
        // 引擎会跨文件复用，每次硬解加载都恢复原来的时序。
        mpv_set_property_string(self->_handle, "video-timing-offset", hardwareDecoding ? "0" : "0.033");
        // 软件加载同时把 hwdec 设为 no，因此这里的 yes 不会产生第二次硬解回退。
        int result = mpv_set_property_string(
            self->_handle,
            "hwdec-software-fallback",
            hardwareDecoding ? "no" : "yes"
        );
        if (result < 0) {
            [self reportFailure:MPVClientFailureDecoderInitialization loadID:loadID];
            [self->_hardwareDecodingByLoadID removeObjectForKey:@(loadID)];
            return;
        }
        result = mpv_set_property_string(
            self->_handle,
            "hwdec",
            hardwareDecoding ? MPVHardwareDecoder.UTF8String : "no"
        );
        if (result < 0) {
            [self reportFailure:MPVClientFailureDecoderInitialization loadID:loadID];
            [self->_hardwareDecodingByLoadID removeObjectForKey:@(loadID)];
            return;
        }
        result = [self executeCommand:@[ @"loadfile", url.path, @"replace" ]];
        if (result < 0) {
            [self reportFailure:[self failureForError:result]
                        loadID:loadID];
            [self->_hardwareDecodingByLoadID removeObjectForKey:@(loadID)];
            return;
        }
        [self->_pendingLoadIDs addObject:@(loadID)];
        self->_hasLoadedFile = NO;
        [self reportState:MPVClientPlaybackStateLoading loadID:loadID];
        result = [self executeCommand:@[ @"set", @"pause", @"no" ]];
        if (result < 0) {
            [self reportFailure:[self failureForError:result]
                        loadID:loadID];
        }
    });
}

- (void)performCommand:(NSArray<NSString *> *)arguments {
    dispatch_async(_queue, ^{
        if (self->_handle == NULL) {
            [self reportFailure:MPVClientFailureEngineUnavailable loadID:self->_requestedLoadID];
            return;
        }

        int result = [self executeCommand:arguments];
        if (result < 0) {
            [self reportFailure:[self failureForError:result]
                        loadID:self->_requestedLoadID];
        }
    });
}

- (int)executeCommand:(NSArray<NSString *> *)arguments {
    const char *command[arguments.count + 1];
    for (NSUInteger index = 0; index < arguments.count; index++) {
        command[index] = arguments[index].UTF8String;
    }
    command[arguments.count] = NULL;

    return mpv_command(_handle, command);
}

- (void)startEventTimer {
    _eventTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_eventTimer, DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_eventTimer, ^{
        [self drainEvents];
    });
    dispatch_resume(_eventTimer);
}

- (void)drainEvents {
    while (_handle != NULL) {
        mpv_event *event = mpv_wait_event(_handle, 0);
        if (event->event_id == MPV_EVENT_NONE) {
            return;
        }

        switch (event->event_id) {
            case MPV_EVENT_START_FILE:
                [self handleStartFile:event];
                break;
            case MPV_EVENT_FILE_LOADED:
                _hasLoadedFile = YES;
                // 同一文件回退到软件解码时，时长可能不再触发变更通知。
                // 在处理续播定位前读取本次加载的时长，后续变化仍由属性通知更新。
                if (_eventLoadID == _requestedLoadID) {
                    _duration = [self doubleProperty:@"duration" fallback:0];
                }
                [self reportQualificationEvent:MPVClientQualificationEventKindFileLoaded
                                        loadID:_eventLoadID];
                if (_pendingSeek.exists && _pendingSeek.loadID == _eventLoadID) {
                    double position = _pendingSeek.position;
                    _pendingSeek = (MPVPendingSeek) { 0 };
                    [self performSeekToPosition:position loadID:_eventLoadID];
                }
                [self reportCurrentPauseState];
                [self reportTrackCatalog];
                [self reportMediaPresentation];
                break;
            case MPV_EVENT_PLAYBACK_RESTART:
                [self reportQualificationEvent:MPVClientQualificationEventKindPlaybackRestart
                                        loadID:_eventLoadID];
                break;
            case MPV_EVENT_PROPERTY_CHANGE:
                [self handlePropertyChange:event];
                break;
            case MPV_EVENT_VIDEO_RECONFIG:
                [self reportMediaPresentation];
                [self reportHardwareFallbackIfNeeded];
                break;
            case MPV_EVENT_END_FILE:
                [self handleEndFile:event];
                break;
            case MPV_EVENT_SHUTDOWN:
                [self reportState:MPVClientPlaybackStateStopped loadID:_requestedLoadID];
                break;
            default:
                break;
        }
    }
}

- (BOOL)hasSelectedVideo {
    return [self integerProperty:@"current-tracks/video/id" fallback:0] > 0
        && ![self flagProperty:@"current-tracks/video/albumart"];
}

- (void)reportHardwareFallbackIfNeeded {
    NSNumber *loadID = @(_eventLoadID);
    // 视频输出拆除也会发出重配事件。切到纯音频或封面时没有需要回退的视频解码器。
    if (_eventLoadID != _requestedLoadID
        || ![_hardwareDecodingByLoadID[loadID] boolValue]
        || [_reportedHardwareFallbackLoadIDs containsObject:loadID]
        || ![self hasSelectedVideo]) {
        return;
    }
    NSString *activeHardwareDecoder = [self stringProperty:@"hwdec-current"];
    if (activeHardwareDecoder == nil) {
        [_reportedHardwareFallbackLoadIDs addObject:loadID];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _queue, ^{
            if (atomic_load_explicit(&self->_shuttingDown, memory_order_acquire)
                || self->_handle == NULL
                || self->_eventLoadID != loadID.unsignedLongLongValue
                || self->_requestedLoadID != self->_eventLoadID
                || ![self->_hardwareDecodingByLoadID[loadID] boolValue]
                || ![self hasSelectedVideo]) {
                [self->_reportedHardwareFallbackLoadIDs removeObject:loadID];
                return;
            }
            NSString *delayedHardwareDecoder = [self stringProperty:@"hwdec-current"];
            if (delayedHardwareDecoder == nil || [delayedHardwareDecoder isEqualToString:@"no"]) {
                [self reportFailure:MPVClientFailureDecoderInitialization loadID:loadID.unsignedLongLongValue];
            } else {
                [self->_reportedHardwareFallbackLoadIDs removeObject:loadID];
            }
        });
        return;
    }
    if (![activeHardwareDecoder isEqualToString:@"no"]) {
        return;
    }
    [_reportedHardwareFallbackLoadIDs addObject:loadID];
    [self reportFailure:MPVClientFailureDecoderInitialization loadID:_eventLoadID];
}

- (void)handleStartFile:(mpv_event *)event {
    mpv_event_start_file *startFile = event->data;
    if (startFile == NULL || _pendingLoadIDs.count == 0) {
        return;
    }
    NSNumber *loadID = _pendingLoadIDs.firstObject;
    [_pendingLoadIDs removeObjectAtIndex:0];
    _loadIDsByPlaylistEntryID[@(startFile->playlist_entry_id)] = loadID;
    _eventLoadID = loadID.unsignedLongLongValue;
    _hasLoadedFile = NO;
    _paused = NO;
    _position = 0;
    _duration = 0;
    _lastTimelineReportTime = 0;
    [_audioTrackIDs removeAllObjects];
    [_subtitleTrackIDs removeAllObjects];
    [_audioIdentifiers removeAllObjects];
    [_subtitleIdentifiers removeAllObjects];
}

- (BOOL)setTrackProperty:(NSString *)property rawID:(NSNumber *)rawID {
    if (_handle == NULL) {
        return NO;
    }
    return mpv_set_property_string(_handle, property.UTF8String, rawID.stringValue.UTF8String) >= 0;
}

- (void)reportTrackCatalog {
    if (_handle == NULL) {
        return;
    }
    int64_t count = 0;
    if (mpv_get_property(_handle, "track-list/count", MPV_FORMAT_INT64, &count) < 0) {
        return;
    }
    NSMutableArray<MPVClientTrack *> *audioTracks = [NSMutableArray array];
    NSMutableArray<MPVClientTrack *> *subtitleTracks = [NSMutableArray array];
    NSInteger audioOrdinal = 0;
    NSInteger subtitleOrdinal = 0;
    for (int64_t index = 0; index < count; index++) {
        NSString *prefix = [NSString stringWithFormat:@"track-list/%lld", index];
        NSString *type = [self stringProperty:[prefix stringByAppendingString:@"/type"]];
        int64_t rawID = [self integerProperty:[prefix stringByAppendingString:@"/id"] fallback:-1];
        if (rawID < 0 || (! [type isEqualToString:@"audio"] && ! [type isEqualToString:@"sub"])) {
            continue;
        }
        NSNumber *rawKey = @(rawID);
        BOOL isAudio = [type isEqualToString:@"audio"];
        if (!isAudio && [self flagProperty:[prefix stringByAppendingString:@"/external"]]) {
            continue;
        }
        NSMutableDictionary<NSNumber *, NSUUID *> *identifiers = isAudio ? _audioIdentifiers : _subtitleIdentifiers;
        NSMutableDictionary<NSUUID *, NSNumber *> *rawIDs = isAudio ? _audioTrackIDs : _subtitleTrackIDs;
        NSUUID *identifier = identifiers[rawKey] ?: [NSUUID UUID];
        identifiers[rawKey] = identifier;
        rawIDs[identifier] = rawKey;
        NSInteger ordinal = isAudio ? ++audioOrdinal : ++subtitleOrdinal;
        MPVClientTrack *track = [[MPVClientTrack alloc]
            initWithIdentifier:identifier
            languageCode:[self stringProperty:[prefix stringByAppendingString:@"/lang"]]
            title:[self stringProperty:[prefix stringByAppendingString:@"/title"]]
            ordinal:ordinal
            isDefault:[self flagProperty:[prefix stringByAppendingString:@"/default"]]
            isForced:[self flagProperty:[prefix stringByAppendingString:@"/forced"]]];
        [isAudio ? audioTracks : subtitleTracks addObject:track];
    }
    if (self.trackCatalogHandler != nil) {
        self.trackCatalogHandler(audioTracks, subtitleTracks, _eventLoadID);
    }
}

- (void)reportMediaPresentation {
    if (_handle == NULL || self.mediaPresentationHandler == nil) {
        return;
    }
    int64_t trackCount = 0;
    mpv_get_property(_handle, "track-list/count", MPV_FORMAT_INT64, &trackCount);
    BOOL hasAudio = NO;
    BOOL hasPlayableVideo = NO;
    BOOL hasArtwork = NO;
    int64_t pixelWidth = 0;
    int64_t pixelHeight = 0;
    for (int64_t index = 0; index < trackCount; index++) {
        NSString *prefix = [NSString stringWithFormat:@"track-list/%lld", index];
        NSString *type = [self stringProperty:[prefix stringByAppendingString:@"/type"]];
        if ([type isEqualToString:@"audio"]) {
            hasAudio = YES;
        } else if ([type isEqualToString:@"video"]) {
            BOOL isArtwork = [self flagProperty:[prefix stringByAppendingString:@"/albumart"]];
            hasArtwork = hasArtwork || isArtwork;
            hasPlayableVideo = hasPlayableVideo || !isArtwork;
            if (!isArtwork && pixelWidth == 0 && pixelHeight == 0) {
                pixelWidth = [self integerProperty:[prefix stringByAppendingString:@"/demux-w"]
                                          fallback:0];
                pixelHeight = [self integerProperty:[prefix stringByAppendingString:@"/demux-h"]
                                           fallback:0];
            }
        }
    }

    NSMutableDictionary<NSString *, NSString *> *metadata = [NSMutableDictionary dictionary];
    int64_t metadataCount = 0;
    if (mpv_get_property(_handle, "metadata/list/count", MPV_FORMAT_INT64, &metadataCount) >= 0) {
        for (int64_t index = 0; index < metadataCount; index++) {
            NSString *prefix = [NSString stringWithFormat:@"metadata/list/%lld", index];
            NSString *key = [self stringProperty:[prefix stringByAppendingString:@"/key"]];
            NSString *value = [self stringProperty:[prefix stringByAppendingString:@"/value"]];
            if (key.length > 0 && value.length > 0) {
                metadata[key.lowercaseString] = value;
            }
        }
    }

    MPVClientMediaKind kind = hasAudio && !hasPlayableVideo
        ? MPVClientMediaKindAudio
        : MPVClientMediaKindVideo;
    // 音频缺少曲名时由界面展示文件名。不能用 media-title 回填，否则会混淆同名的真实曲名。
    NSString *title = metadata[@"title"];
    if (!title) {
        title = kind == MPVClientMediaKindAudio
            ? @""
            : ([self stringProperty:@"media-title"] ?: NSLocalizedString(@"media.unknownTitle", nil));
    }
    MPVClientMediaPresentation *presentation = [[MPVClientMediaPresentation alloc]
        initWithKind:kind
        title:title
        artist:metadata[@"artist"]
        album:metadata[@"album"]
        hasArtwork:hasArtwork
        pixelWidth:(NSInteger)(pixelWidth > 0
            ? pixelWidth
            : [self integerProperty:@"width" fallback:0])
        pixelHeight:(NSInteger)(pixelHeight > 0
            ? pixelHeight
            : [self integerProperty:@"height" fallback:0])];
    self.mediaPresentationHandler(presentation, _eventLoadID);
}

- (nullable NSString *)stringProperty:(NSString *)name {
    char *value = mpv_get_property_string(_handle, name.UTF8String);
    if (value == NULL) {
        return nil;
    }
    NSString *result = [NSString stringWithUTF8String:value];
    mpv_free(value);
    return result;
}

- (int64_t)integerProperty:(NSString *)name fallback:(int64_t)fallback {
    int64_t value = fallback;
    return mpv_get_property(_handle, name.UTF8String, MPV_FORMAT_INT64, &value) < 0 ? fallback : value;
}

- (BOOL)flagProperty:(NSString *)name {
    int value = 0;
    return mpv_get_property(_handle, name.UTF8String, MPV_FORMAT_FLAG, &value) >= 0 && value != 0;
}

- (void)handlePropertyChange:(mpv_event *)event {
    if (!_hasLoadedFile) {
        return;
    }
    mpv_event_property *property = event->data;
    if (property == NULL || property->data == NULL) {
        return;
    }
    if (strcmp(property->name, "pause") == 0 && property->format == MPV_FORMAT_FLAG) {
        int paused = *(int *)property->data;
        [self reportState:paused ? MPVClientPlaybackStatePaused : MPVClientPlaybackStatePlaying
                  loadID:_eventLoadID];
    } else if (strcmp(property->name, "time-pos") == 0 && property->format == MPV_FORMAT_DOUBLE) {
        _position = *(double *)property->data;
        // 连续拖动可让前一个位置消耗强制回报。暂停时没有后续时钟推进来补发最终位置。
        BOOL force = _paused || _forceNextPositionReport;
        _forceNextPositionReport = NO;
        [self reportTimelineIfNeeded:force];
    } else if (strcmp(property->name, "duration") == 0 && property->format == MPV_FORMAT_DOUBLE) {
        _duration = *(double *)property->data;
        [self reportTimelineIfNeeded:YES];
    } else if (strcmp(property->name, "speed") == 0 && property->format == MPV_FORMAT_DOUBLE) {
        _playbackRate = *(double *)property->data;
        [self reportSettings];
    } else if (strcmp(property->name, "volume") == 0 && property->format == MPV_FORMAT_DOUBLE) {
        _playerVolume = *(double *)property->data / 100;
        [self reportSettings];
    } else if (strcmp(property->name, "mute") == 0 && property->format == MPV_FORMAT_FLAG) {
        _muted = *(int *)property->data != 0;
        [self reportSettings];
    }
}

- (void)reportSettings {
    if (self.settingsHandler != nil) {
        self.settingsHandler(_playbackRate, _playerVolume, _muted, _eventLoadID);
    }
}

- (void)reportTimelineIfNeeded:(BOOL)force {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && now - _lastTimelineReportTime < 0.25) {
        return;
    }
    _lastTimelineReportTime = now;
    if (self.timelineHandler != nil) {
        self.timelineHandler(MAX(0, _position), MAX(0, _duration), _eventLoadID);
    }
    if (now - _lastQualificationSampleTime >= 0.25) {
        _lastQualificationSampleTime = now;
        [self reportQualificationEvent:MPVClientQualificationEventKindSteadyStateSample
                                loadID:_eventLoadID];
    }
}

- (void)reportQualificationEvent:(MPVClientQualificationEventKind)kind
                          loadID:(uint64_t)loadID {
    [self reportQualificationEvent:kind loadID:loadID seekTarget:nil];
}

- (void)reportQualificationEvent:(MPVClientQualificationEventKind)kind
                          loadID:(uint64_t)loadID
                      seekTarget:(nullable NSNumber *)seekTarget {
    if (self.qualificationEventHandler == nil || _handle == NULL) {
        return;
    }
    MPVClientQualificationEvent *event = [[MPVClientQualificationEvent alloc]
        initWithKind:kind
        loadID:loadID
        monotonicMilliseconds:NSProcessInfo.processInfo.systemUptime * 1000
        position:MAX(0, _position)
        decoderDroppedFrames:[self integerProperty:@"decoder-frame-drop-count" fallback:-1]
        outputDroppedFrames:[self integerProperty:@"frame-drop-count" fallback:-1]
        mistimedFrames:[self integerProperty:@"mistimed-frame-count" fallback:-1]
        avSyncSeconds:[self doubleProperty:@"avsync" fallback:NAN]];
    event.seekTargetSeconds = seekTarget;
    if (kind == MPVClientQualificationEventKindPlaybackRestart && [self hasSelectedVideo]) {
        NSString *decoder = [self stringProperty:@"hwdec-current"];
        if (decoder.length > 0) {
            event.videoToolboxActive = @([decoder isEqualToString:MPVHardwareDecoder]);
        }
    }
    self.qualificationEventHandler(event);
}

- (void)performSeekToPosition:(double)position loadID:(uint64_t)loadID {
    _subtitleSelection = nil;
    NSString *value = [NSString stringWithFormat:@"%.6f", position];
    _forceNextPositionReport = YES;
    [self reportQualificationEvent:MPVClientQualificationEventKindSeekRequested
                            loadID:loadID
                        seekTarget:@(position)];
    int result = [self executeCommand:@[ @"seek", value, @"absolute+exact" ]];
    if (result < 0) {
        _forceNextPositionReport = NO;
        [self reportFailure:[self failureForError:result] loadID:loadID];
    }
}

- (double)doubleProperty:(NSString *)name fallback:(double)fallback {
    double value = fallback;
    return mpv_get_property(_handle, name.UTF8String, MPV_FORMAT_DOUBLE, &value) < 0
        ? fallback
        : value;
}

- (void)handleEndFile:(mpv_event *)event {
    mpv_event_end_file *endFile = event->data;
    uint64_t loadID = _eventLoadID;
    NSNumber *playlistEntryID = nil;
    NSNumber *mappedLoadID = nil;
    if (endFile != NULL) {
        playlistEntryID = @(endFile->playlist_entry_id);
        mappedLoadID = _loadIDsByPlaylistEntryID[playlistEntryID];
        if (mappedLoadID != nil) {
            loadID = mappedLoadID.unsignedLongLongValue;
        }
    }
    if (loadID == _eventLoadID) {
        _hasLoadedFile = NO;
    }
    if (_pendingSeek.exists && _pendingSeek.loadID == loadID) {
        _pendingSeek = (MPVPendingSeek) { 0 };
    }
    if (endFile != NULL && endFile->reason == MPV_END_FILE_REASON_ERROR) {
        [self reportFailure:[self failureForError:endFile->error]
                    loadID:loadID];
    } else if (endFile != NULL && endFile->reason == MPV_END_FILE_REASON_EOF) {
        if (self.playbackEndedHandler != nil) {
            self.playbackEndedHandler(loadID);
        }
    } else if ((mappedLoadID != nil && endFile->reason == MPV_END_FILE_REASON_STOP)
               || loadID == _requestedLoadID) {
        [self reportState:MPVClientPlaybackStateStopped loadID:loadID];
    }
    if (playlistEntryID != nil) {
        [_loadIDsByPlaylistEntryID removeObjectForKey:playlistEntryID];
    }
    [_hardwareDecodingByLoadID removeObjectForKey:@(loadID)];
    [_reportedHardwareFallbackLoadIDs removeObject:@(loadID)];
}

- (void)reportCurrentPauseState {
    int paused = 0;
    if (mpv_get_property(_handle, "pause", MPV_FORMAT_FLAG, &paused) < 0) {
        return;
    }
    [self reportState:paused ? MPVClientPlaybackStatePaused : MPVClientPlaybackStatePlaying
              loadID:_eventLoadID];
}

- (MPVClientFailure)failureForError:(int)error {
    switch (error) {
        case MPV_ERROR_LOADING_FAILED:
            return MPVClientFailureUnreadable;
        case MPV_ERROR_UNKNOWN_FORMAT:
        case MPV_ERROR_UNSUPPORTED:
            return MPVClientFailureUnsupported;
        case MPV_ERROR_AO_INIT_FAILED:
        case MPV_ERROR_VO_INIT_FAILED:
            return MPVClientFailureEngineUnavailable;
        case MPV_ERROR_NOTHING_TO_PLAY:
        case MPV_ERROR_GENERIC:
            return MPVClientFailureCorrupted;
        default:
            return MPVClientFailureCorrupted;
    }
}

- (void)reportState:(MPVClientPlaybackState)state loadID:(uint64_t)loadID {
    if (loadID == _eventLoadID) {
        // 暂停后没有下一次时钟推进来补发被节流的进度。定位中的位置仍由定位回报确认。
        if (state == MPVClientPlaybackStatePaused && !_paused && _hasLoadedFile
            && loadID == _requestedLoadID && ![self flagProperty:@"seeking"]) {
            _position = [self doubleProperty:@"time-pos" fallback:_position];
            [self reportTimelineIfNeeded:YES];
        }
        _paused = state == MPVClientPlaybackStatePaused;
    }
    if (self.stateHandler != nil) {
        self.stateHandler(state, loadID);
    }
}

- (void)reportFailure:(MPVClientFailure)failure loadID:(uint64_t)loadID {
    if (self.failureHandler != nil) {
        self.failureHandler(failure, loadID);
    }
}

@end

#pragma clang diagnostic pop
