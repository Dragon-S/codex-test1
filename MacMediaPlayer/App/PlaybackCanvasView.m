#define GL_SILENCE_DEPRECATION
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import "PlaybackCanvasView.h"
#import <OpenGL/gl3.h>
#import <OpenGL/OpenGL.h>

NSNotificationName const PlaybackCanvasDidPrepareNotification = @"PlaybackCanvasDidPrepare";

void PlaybackWithCurrentContext(NSOpenGLContext *context, void (NS_NOESCAPE ^work)(void)) {
    CGLContextObj gl = context.CGLContextObj;
    if (!gl || CGLLockContext(gl) != kCGLNoError) {
        return;
    }
    NSOpenGLContext *previous = NSOpenGLContext.currentContext;
    [context makeCurrentContext];
    if (NSOpenGLContext.currentContext == context && CGLGetCurrentContext() == gl) {
        work();
    }
    if (previous != nil) {
        [previous makeCurrentContext];
    } else {
        [NSOpenGLContext clearCurrentContext];
    }
    CGLUnlockContext(gl);
}

// 读取前确认 CPU 缓冲区的行布局，避免把渲染器的像素偏移或行跨度带入截图。
static BOOL ReadFrontBuffer(NSBitmapImageRep *frame, void (NS_NOESCAPE ^recordTime)(double)) {
    const GLenum zeroState[] = {
        GL_READ_FRAMEBUFFER_BINDING, GL_PIXEL_PACK_BUFFER_BINDING,
        GL_PACK_ROW_LENGTH, GL_PACK_SKIP_PIXELS, GL_PACK_SKIP_ROWS,
    };
    for (size_t i = 0; i < sizeof(zeroState) / sizeof(zeroState[0]); i++) {
        GLint value = 0;
        glGetIntegerv(zeroState[i], &value);
        if (value != 0) {
            return NO;
        }
    }
    GLint buffer = 0, alignment = 0;
    glGetIntegerv(GL_READ_BUFFER, &buffer);
    glGetIntegerv(GL_PACK_ALIGNMENT, &alignment);
    glPixelStorei(GL_PACK_ALIGNMENT, 4);
    glReadBuffer(GL_FRONT);
    recordTime(NSProcessInfo.processInfo.systemUptime);
    glReadPixels(0, 0, (GLsizei)frame.pixelsWide, (GLsizei)frame.pixelsHigh,
                 GL_RGBA, GL_UNSIGNED_BYTE, frame.bitmapData);
    GLenum error = glGetError();
    glReadBuffer((GLenum)buffer);
    glPixelStorei(GL_PACK_ALIGNMENT, alignment);
    return error == GL_NO_ERROR;
}

@implementation PlaybackCanvasView

- (instancetype)initWithFrame:(NSRect)frameRect {
    NSOpenGLPixelFormatAttribute attributes[] = {
        // libmpv 直接映射 VideoToolbox 的 IOSurface 需要支持矩形纹理的核心上下文。
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion3_2Core,
        NSOpenGLPFAAccelerated,
        NSOpenGLPFADoubleBuffer,
        NSOpenGLPFAAllowOfflineRenderers,
        NSOpenGLPFAColorSize, 24,
        NSOpenGLPFAAlphaSize, 8,
        0,
    };
    NSOpenGLPixelFormat *pixelFormat = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
    self = [super initWithFrame:frameRect pixelFormat:pixelFormat];
    if (self == nil) {
        return nil;
    }
    self.wantsBestResolutionOpenGLSurface = YES;
    self.accessibilityElement = YES;
    self.accessibilityRole = NSAccessibilityGroupRole;
    self.accessibilityLabel = NSLocalizedString(@"accessibility.playbackCanvas", nil);
    GLint swapInterval = 1;
    [self.openGLContext setValues:&swapInterval forParameter:NSOpenGLContextParameterSwapInterval];
    return self;
}

- (void)prepareOpenGL {
    [super prepareOpenGL];
    NSOpenGLContext *context = self.openGLContext;
    PlaybackWithCurrentContext(context, ^{
        glClearColor(0, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
        [context flushBuffer];
    });
    // 首次挂接窗口可能晚于单帧封面或暂停帧的解码。初始化画布后需要重绘已缓存的帧。
    [NSNotificationCenter.defaultCenter postNotificationName:PlaybackCanvasDidPrepareNotification object:self];
}

- (NSBitmapImageRep *)presentedFrameForQualificationAtRead:(void (NS_NOESCAPE ^ _Nonnull)(double))recordTime {
    NSAssert(NSThread.isMainThread, @"必须在主线程检查画布的可见性和尺寸");
    NSOpenGLContext *context = self.openGLContext;
    NSSize size = [self convertSizeToBacking:self.bounds.size];
    GLsizei width = (GLsizei)size.width;
    GLsizei height = (GLsizei)size.height;
    if (!context || !self.window.isVisible || width <= 0 || height <= 0) {
        return nil;
    }
    NSBitmapImageRep *frame = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 4 bitsPerPixel:32];
    if (!frame.bitmapData) {
        return nil;
    }

    // 只读取当前画布已经显示的像素，包含 libmpv 合成的字幕，不含上层控制条。
    __block BOOL read = NO;
    PlaybackWithCurrentContext(context, ^{
        read = ReadFrontBuffer(frame, recordTime);
    });
    if (!read) {
        return nil;
    }

    // OpenGL 从底行读起，PNG 从顶行写入。
    NSInteger stride = frame.bytesPerRow;
    NSMutableData *scratch = [NSMutableData dataWithLength:stride];
    for (NSInteger y = 0; y < height / 2; y++) {
        unsigned char *top = frame.bitmapData + y * stride;
        unsigned char *bottom = frame.bitmapData + (height - y - 1) * stride;
        memcpy(scratch.mutableBytes, top, stride);
        memcpy(top, bottom, stride);
        memcpy(bottom, scratch.bytes, stride);
    }
    return frame;
}

@end

#pragma clang diagnostic pop
