#import <AppKit/AppKit.h>
#import "Media.h"

@interface SRDesktopView : NSView
- (void)prepareVideo:(AVSampleBufferDisplayLayer *)layer;
- (void)finishVideo:(AVSampleBufferDisplayLayer *)layer;
@property(nonatomic) CGSize streamSize;
@property(nonatomic) BOOL acceptsRemoteInput, usesHostCursor, stretchToFill;
@property(nonatomic, copy) void (^activity)(void);
- (void)showTitle:(NSString *)title detail:(NSString *)detail;
- (void)showVideo;
- (void)releaseInput;
- (void)syncPointer;
@end
