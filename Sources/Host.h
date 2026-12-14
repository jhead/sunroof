#import <Foundation/Foundation.h>
#include <Limelight.h>

@interface SRHost : NSObject
@property(nonatomic, copy) NSString *name, *address, *hostID;
@property(nonatomic) NSInteger port, width, height, fps, bitrate;
@property(nonatomic, copy) NSData *certificate, *privateKey, *serverCertificate;
@property(nonatomic) BOOL playAudioOnHost;
+ (instancetype)pairedHost:(NSError **)error;
@end

NSError *SRError(NSString *description);

@interface SRControl : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
- (instancetype)initWithHost:(SRHost *)host error:(NSError **)error;
- (NSXMLElement *)request:(NSString *)verb query:(NSString *)query error:(NSError **)error;
- (void)cancel;
@end

NSString *SRField(NSXMLElement *element, NSString *name);
