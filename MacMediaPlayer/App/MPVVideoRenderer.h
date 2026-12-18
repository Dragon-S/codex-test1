#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#import <AppKit/AppKit.h>
#import <mpv/client.h>

NS_ASSUME_NONNULL_BEGIN

@interface MPVVideoRenderer : NSObject
- (nullable instancetype)initWithHandle:(mpv_handle *)handle
                                  view:(NSOpenGLView *)view
                          didPresentAt:(void (^)(double))didPresentAt;
- (void)shutdown;
@end

NS_ASSUME_NONNULL_END
#pragma clang diagnostic pop
