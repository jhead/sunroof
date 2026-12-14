#import <AVFoundation/AVFoundation.h>
#include <Limelight.h>

@interface SRMedia : NSObject
@property(nonatomic, readonly) AVSampleBufferDisplayLayer *display;
@property(nonatomic, copy) void (^firstFrame)(CGSize videoSize);
@property(atomic) BOOL muted;
@property(nonatomic, readonly) unsigned long frames, audioPackets;
- (int)submit:(PDECODE_UNIT)unit;
- (int)openAudio:(POPUS_MULTISTREAM_CONFIGURATION)config;
- (void)playAudio:(char *)data length:(int)length;
- (void)closeAudio;
@end
