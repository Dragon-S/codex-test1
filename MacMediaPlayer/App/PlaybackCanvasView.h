#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import <AppKit/AppKit.h>

FOUNDATION_EXPORT NSNotificationName const _Nonnull PlaybackCanvasDidPrepareNotification;

// 画布初始化、视频绘制和字幕取证共用同一个 OpenGL 上下文。
void PlaybackWithCurrentContext(NSOpenGLContext * _Nullable context, void (NS_NOESCAPE ^ _Nonnull work)(void));

@interface PlaybackCanvasView : NSOpenGLView
- (nullable NSBitmapImageRep *)presentedFrameForQualificationAtRead:(void (NS_NOESCAPE ^ _Nonnull)(double))recordTime;
@end

#pragma clang diagnostic pop
