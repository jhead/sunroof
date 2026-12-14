#import "Host.h"
#import "Media.h"

@interface SRSession : NSObject
@property(nonatomic, readonly) SRMedia *media;
@property(atomic, readonly) BOOL cancelled;
@property(nonatomic, copy) void (^inputAvailability)(BOOL available);
@property(nonatomic, copy) void (^finished)(NSString *reason);
- (void)start:(SRHost *)host;
- (void)cancel;
@end
