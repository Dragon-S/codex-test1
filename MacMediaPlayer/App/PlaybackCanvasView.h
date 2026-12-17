#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import <AppKit/AppKit.h>

@interface PlaybackCanvasView : NSOpenGLView
- (nullable NSBitmapImageRep *)presentedFrameForQualification;
@end

#pragma clang diagnostic pop
