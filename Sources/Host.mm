#import "Host.h"
#import <Security/Security.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>

NSError *SRError(NSString *description) {
    return [NSError errorWithDomain:@"Sunroof" code:1 userInfo:@{NSLocalizedDescriptionKey:description}];
}
NSString *SRField(NSXMLElement *element, NSString *name) {
    return [element elementsForName:name].firstObject.stringValue;
}

@implementation SRHost
+ (instancetype)pairedHost:(NSError **)error {
    NSString *path = [@"~/Library/Preferences/com.moonlight-stream.Moonlight.plist" stringByExpandingTildeInPath];
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:path] error:nil];
    for (NSInteger i = 1; i <= [prefs[@"hosts.size"] integerValue]; i++) {
        NSString *prefix = [NSString stringWithFormat:@"hosts.%ld.", (long)i];
        id (^value)(NSString *) = ^id(NSString *key) { return prefs[[prefix stringByAppendingString:key]]; };
        NSString *address = value(@"localaddress");
        NSNumber *port = value(@"localport");
        if (!address.length) { address = value(@"manualaddress"); port = value(@"manualport"); }
        if (!address.length || ![value(@"srvcert") length] || ![prefs[@"certificate"] length] || ![prefs[@"key"] length]) continue;
        SRHost *host = [SRHost new];
        host.name = value(@"hostname") ?: address;
        host.address = address;
        host.hostID = value(@"uuid");
        host.port = port.integerValue ?: 47989;
        host.certificate = prefs[@"certificate"];
        host.privateKey = prefs[@"key"];
        host.serverCertificate = value(@"srvcert");
        host.width = [prefs[@"width"] integerValue] ?: 1920;
        host.height = [prefs[@"height"] integerValue] ?: 1080;
        host.fps = [prefs[@"fps"] integerValue] ?: 60;
        host.bitrate = [prefs[@"bitrate"] integerValue] ?: 20000;
        host.playAudioOnHost = [prefs[@"hostaudio"] boolValue];
        return host;
    }
    if (error) *error = SRError(@"Pair your PC in Moonlight and launch Desktop once. Sunroof will pick up the pairing automatically.");
    return nil;
}
@end

// Convert Moonlight's PEM identity in memory. macOS 15+ can use this identity
// for mutual TLS without persisting a second copy in the login keychain.
static X509 *readCertificate(NSData *pem) {
    BIO *bio = BIO_new_mem_buf(pem.bytes, (int)pem.length);
    X509 *cert = bio ? PEM_read_bio_X509(bio, nullptr, nullptr, nullptr) : nullptr;
    BIO_free(bio);
    return cert;
}
static NSURLCredential *clientCredential(SRHost *host) {
    X509 *cert = readCertificate(host.certificate);
    BIO *bio = BIO_new_mem_buf(host.privateKey.bytes, (int)host.privateKey.length);
    EVP_PKEY *key = bio ? PEM_read_bio_PrivateKey(bio, nullptr, nullptr, nullptr) : nullptr;
    NSString *pass = NSUUID.UUID.UUIDString;
    PKCS12 *p12 = cert && key ? PKCS12_create(pass.UTF8String, "Sunroof", key, cert, nullptr,
        NID_pbe_WithSHA1And3_Key_TripleDES_CBC, NID_pbe_WithSHA1And3_Key_TripleDES_CBC, 2048, 2048, 0) : nullptr;
    unsigned char *bytes = nullptr;
    int size = p12 ? i2d_PKCS12(p12, &bytes) : 0;
    NSURLCredential *credential = nil;
    if (size > 0) {
        NSDictionary *options = @{(__bridge id)kSecImportExportPassphrase:pass, (__bridge id)kSecImportToMemoryOnly:@YES};
        CFArrayRef items = nullptr;
        NSData *data = [NSData dataWithBytesNoCopy:bytes length:size freeWhenDone:NO];
        if (SecPKCS12Import((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options, &items) == errSecSuccess) {
            NSDictionary *item = [(__bridge NSArray *)items firstObject];
            SecIdentityRef identity = (__bridge SecIdentityRef)item[(__bridge id)kSecImportItemIdentity];
            if (identity) credential = [NSURLCredential credentialWithIdentity:identity certificates:nil persistence:NSURLCredentialPersistenceNone];
        }
        if (items) CFRelease(items);
    }
    OPENSSL_clear_free(bytes, MAX(0, size));
    PKCS12_free(p12); EVP_PKEY_free(key); BIO_free(bio); X509_free(cert);
    return credential;
}

@implementation SRControl {
    SRHost *_host;
    NSURLCredential *_credential;
    NSData *_pin;
    NSURLSession *_session;
}
- (instancetype)initWithHost:(SRHost *)host error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _host = host;
    _credential = clientCredential(host);
    X509 *cert = readCertificate(host.serverCertificate);
    unsigned char *bytes = nullptr;
    int size = cert ? i2d_X509(cert, &bytes) : 0;
    if (size > 0) _pin = [NSData dataWithBytes:bytes length:size];
    OPENSSL_free(bytes); X509_free(cert);
    if (!_credential || !_pin) {
        *error = SRError(@"Could not read the Moonlight pairing identity. Pair the PC again in Moonlight.");
        return nil;
    }
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.URLCredentialStorage = nil;
    config.URLCache = nil;
    config.connectionProxyDictionary = @{};
    config.HTTPShouldSetCookies = NO;
    config.timeoutIntervalForRequest = 5;
    config.timeoutIntervalForResource = 12;
    _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
    return self;
}
- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
    completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))complete {
    NSURLProtectionSpace *space = challenge.protectionSpace;
    if ([space.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust]) {
        SecTrustRef trust = space.serverTrust;
        NSArray *chain = trust ? CFBridgingRelease(SecTrustCopyCertificateChain(trust)) : nil;
        SecCertificateRef leaf = (__bridge SecCertificateRef)chain.firstObject;
        NSData *der = leaf ? CFBridgingRelease(SecCertificateCopyData(leaf)) : nil;
        if (der && [_pin isEqual:der]) {
            complete(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
            return;
        }
    } else if ([space.authenticationMethod isEqual:NSURLAuthenticationMethodClientCertificate] && !challenge.previousFailureCount) {
        complete(NSURLSessionAuthChallengeUseCredential, _credential);
        return;
    }
    complete(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))complete {
    complete(nil);
}
- (NSXMLElement *)request:(NSString *)verb query:(NSString *)query error:(NSError **)error {
    NSURLComponents *url = [NSURLComponents new];
    url.scheme = @"https";
    url.host = _host.address;
    url.port = @(_host.port - 5); // Sunshine HTTPS port is offset from its configured base port.
    url.path = [@"/" stringByAppendingString:verb];
    NSString *uuid = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    url.percentEncodedQuery = [NSString stringWithFormat:@"uniqueid=0123456789ABCDEF&uuid=%@%@", uuid, query ?: @""];
    if (!url.URL) { *error = SRError(@"The saved Sunshine address is invalid."); return nil; }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *body;
    __block NSError *failure;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url.URL];
    [request setValue:@"close" forHTTPHeaderField:@"Connection"];
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *e) {
        body = data; failure = e;
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (failure) { *error = SRError([NSString stringWithFormat:@"%@ — %@", _host.name, failure.localizedDescription]); return nil; }
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:body options:NSXMLNodeLoadExternalEntitiesNever error:&failure];
    NSXMLElement *root = doc.rootElement;
    if (!root || ![root.name isEqual:@"root"] || [[root attributeForName:@"status_code"].stringValue intValue] != 200) {
        *error = SRError([root attributeForName:@"status_message"].stringValue ?: @"Sunshine returned an invalid response.");
        return nil;
    }
    return root;
}
- (void)cancel { [_session invalidateAndCancel]; }
@end
