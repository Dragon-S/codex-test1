#define GL_SILENCE_DEPRECATION
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import "MPVVideoRenderer.h"
#import "PlaybackCanvasView.h"
#import <mpv/render_gl.h>
#import <OpenGL/OpenGL.h>
#import <dlfcn.h>

static void *MPVGetOpenGLProcAddress(void *context, const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

@interface MPVVideoRenderer () {
    dispatch_queue_t _drawQueue;
    __weak NSOpenGLView *_view;
    NSOpenGLContext *_gl;
    mpv_render_context *_renderer;
    NSSize _backingSize;
    void (^_didPresentAt)(double);
}
- (void)requestFrame;
@end

static void MPVRenderUpdate(void *context) {
    [(__bridge MPVVideoRenderer *)context requestFrame];
}

@implementation MPVVideoRenderer

- (instancetype)initWithHandle:(mpv_handle *)handle
                         view:(NSOpenGLView *)view
                 didPresentAt:(void (^)(double))didPresentAt {
    self = [super init];
    if (self == nil || !view.openGLContext) {
        return nil;
    }
    _view = view;
    _gl = view.openGLContext;
    _backingSize = [view convertSizeToBacking:view.bounds.size];
    _didPresentAt = [didPresentAt copy];
    _drawQueue = dispatch_queue_create("com.dragon-s.MacMediaPlayer.render", DISPATCH_QUEUE_SERIAL);
    PlaybackWithCurrentContext(_gl, ^{
        [self->_gl update];
        mpv_opengl_init_params gl = { .get_proc_address = MPVGetOpenGLProcAddress };
        mpv_render_param parameters[] = {
            { MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL },
            { MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl },
            { MPV_RENDER_PARAM_INVALID, NULL },
        };
        if (mpv_render_context_create(&self->_renderer, handle, parameters) < 0) {
            self->_renderer = NULL;
            return;
        }
        mpv_render_context_set_update_callback(self->_renderer, MPVRenderUpdate, (__bridge void *)self);
    });
    if (!_renderer) {
        return nil;
    }
    view.postsFrameChangedNotifications = YES;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(resize:) name:NSViewFrameDidChangeNotification object:view];
    [center addObserver:self selector:@selector(resize:) name:NSWindowDidChangeBackingPropertiesNotification object:nil];
    return self;
}

// AppKit 只在主线程更新视图。文件面板接管事件期间，绘制队列仍能使用上次确认的像素尺寸。
- (void)resize:(NSNotification *)note {
    NSOpenGLView *view = _view;
    if (!view || (note.object != view && note.object != view.window)) {
        return;
    }
    NSSize size = [view convertSizeToBacking:view.bounds.size];
    PlaybackWithCurrentContext(_gl, ^{ [self->_gl update]; });
    dispatch_async(_drawQueue, ^{
        self->_backingSize = size;
        [self drawFrame];
    });
}

- (void)requestFrame {
    dispatch_async(_drawQueue, ^{ [self drawFrame]; });
}

- (void)drawFrame {
    if (!_renderer || _backingSize.width <= 0 || _backingSize.height <= 0) {
        return;
    }
    PlaybackWithCurrentContext(_gl, ^{
        uint64_t flags = mpv_render_context_update(self->_renderer);
        mpv_opengl_fbo framebuffer = {
            .w = (int)self->_backingSize.width,
            .h = (int)self->_backingSize.height,
        };
        int flipY = 1;
        mpv_render_param parameters[] = {
            { MPV_RENDER_PARAM_OPENGL_FBO, &framebuffer },
            { MPV_RENDER_PARAM_FLIP_Y, &flipY },
            { MPV_RENDER_PARAM_INVALID, NULL },
        };
        int result = mpv_render_context_render(self->_renderer, parameters);
        [self->_gl flushBuffer];
        mpv_render_context_report_swap(self->_renderer);
        if (result >= 0 && (flags & MPV_RENDER_UPDATE_FRAME) != 0) {
            self->_didPresentAt(NSProcessInfo.processInfo.systemUptime);
        }
    });
}

- (void)shutdown {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    // 先让已排队的帧完成，再注销回调。最后到达的请求在队列上看到空指针后退出。
    dispatch_sync(_drawQueue, ^{
        mpv_render_context *renderer = self->_renderer;
        if (!renderer) {
            return;
        }
        self->_renderer = NULL;
        // 结束播放时即使画布已经失效，也必须撤掉回调，并在销毁播放器之前释放渲染器。
        CGLContextObj gl = self->_gl.CGLContextObj;
        CGLContextObj previous = CGLGetCurrentContext();
        BOOL locked = gl && CGLLockContext(gl) == kCGLNoError;
        CGLSetCurrentContext(gl);
        mpv_render_context_set_update_callback(renderer, NULL, NULL);
        mpv_render_context_free(renderer);
        CGLSetCurrentContext(previous);
        if (locked) {
            CGLUnlockContext(gl);
        }
    });
}

@end

#pragma clang diagnostic pop
