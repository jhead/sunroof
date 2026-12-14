#import "Session.h"
#import <arpa/inet.h>

@implementation SRSession {
    SRControl *_control;
    dispatch_semaphore_t _ended;
    BOOL _startingCore;
    int _endCode, _failedStage;
}
// moonlight-common-c supports one active connection and several callbacks have
// no context argument. The app waits for full teardown before creating another.
static SRSession *activeSession;
- (instancetype)init {
    if ((self = [super init])) {
        _media = [SRMedia new];
        _ended = dispatch_semaphore_create(0);
    }
    return self;
}
- (void)cancel {
    @synchronized (self) {
        if (_cancelled) return;
        _cancelled = YES;
        [_control cancel];
        if (_startingCore) LiInterruptConnection();
        dispatch_semaphore_signal(_ended);
    }
}
- (BOOL)cancelled { @synchronized (self) { return _cancelled; } }
@synthesize cancelled = _cancelled;
static void transportLog(const char *format, ...) {
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}
static int submit(PDECODE_UNIT unit) {
    @autoreleasepool { return [activeSession.media submit:unit]; }
}
static int openAudio(int format, POPUS_MULTISTREAM_CONFIGURATION opus, void *context, int flags) {
    @autoreleasepool { return [activeSession.media openAudio:opus]; }
}
static void audio(char *data, int size) {
    @autoreleasepool { [activeSession.media playAudio:data length:size]; }
}
static void closeAudio() { [activeSession.media closeAudio]; }
static void terminated(int code) {
    SRSession *session = activeSession;
    if (session) {
        @synchronized (session) {
            session->_endCode = code;
            dispatch_semaphore_signal(session->_ended);
        }
    }
}
- (void)start:(SRHost *)host {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError *error = nil;
            SRControl *control = [[SRControl alloc] initWithHost:host error:&error];
            @synchronized (self) { self->_control = control; }
            if (control && !self.cancelled) [self stream:host control:control error:&error];
            [control cancel];
            @synchronized (self) { self->_control = nil; }
            NSLog(@"Stream ended (%lu video frames, %lu audio packets)%@", self.media.frames, self.media.audioPackets,
                  self.cancelled ? @"" : [NSString stringWithFormat:@" — %@", error.localizedDescription ?: @"Disconnected"]);
            dispatch_async(dispatch_get_main_queue(), ^{ self.finished(error.localizedDescription ?: @"Disconnected"); });
        }
    });
}
- (void)stream:(SRHost *)host control:(SRControl *)control error:(NSError **)error {
    NSXMLElement *info = [control request:@"serverinfo" query:nil error:error];
    if (!info || self.cancelled) return;
    if (![SRField(info, @"PairStatus") isEqual:@"1"] || (host.hostID.length && [host.hostID caseInsensitiveCompare:SRField(info, @"uniqueid") ?: @""] != NSOrderedSame)) {
        *error = SRError(@"Sunshine no longer recognizes this pairing. Pair the PC again in Moonlight.");
        return;
    }
    int running = [SRField(info, @"state") hasSuffix:@"_SERVER_BUSY"] ? SRField(info, @"currentgame").intValue : 0;
    int appID = running;
    if (!appID) {
        NSXMLElement *apps = [control request:@"applist" query:nil error:error];
        if (!apps || self.cancelled) return;
        for (NSXMLElement *app in [apps elementsForName:@"App"]) {
            NSString *name = SRField(app, @"AppTitle");
            if (name && [name caseInsensitiveCompare:@"Desktop"] == NSOrderedSame) {
                appID = SRField(app, @"ID").intValue;
                break;
            }
        }
        if (!appID) { *error = SRError(@"Add an application named Desktop in Sunshine."); return; }
    }

    STREAM_CONFIGURATION cfg;
    LiInitializeStreamConfiguration(&cfg);
    cfg.width = (int)host.width; cfg.height = (int)host.height;
    cfg.fps = (int)host.fps; cfg.bitrate = (int)host.bitrate;
    cfg.packetSize = 1392; cfg.streamingRemotely = STREAM_CFG_AUTO;
    cfg.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    cfg.supportedVideoFormats = VIDEO_FORMAT_H264;
    cfg.encryptionFlags = ENCFLG_ALL;
    cfg.colorSpace = COLORSPACE_REC_709;
    arc4random_buf(cfg.remoteInputAesKey, sizeof(cfg.remoteInputAesKey));
    uint32_t keyID = arc4random();
    uint32_t networkID = htonl(keyID);
    memcpy(cfg.remoteInputAesIv, &networkID, sizeof(networkID));
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (unsigned char byte : cfg.remoteInputAesKey) [hex appendFormat:@"%02x", byte];
    NSString *query = [NSString stringWithFormat:@"&appid=%d&mode=%dx%dx%d&additionalStates=1&sops=1&rikey=%@&rikeyid=%d&localAudioPlayMode=%d&surroundAudioInfo=%d&remoteControllersBitmap=0&gcmap=0&gcpersist=0%s",
        appID, cfg.width, cfg.height, cfg.fps, hex, (int32_t)keyID, host.playAudioOnHost,
        SURROUNDAUDIOINFO_FROM_AUDIO_CONFIGURATION(cfg.audioConfiguration), LiGetLaunchUrlQueryParameters()];
    NSXMLElement *launch = [control request:running ? @"resume" : @"launch" query:query error:error];
    if (!launch || self.cancelled) return;
    // Keep the NSString storage alive across the C handshake.
    __attribute__((objc_precise_lifetime)) NSString *version = SRField(info, @"appversion");
    __attribute__((objc_precise_lifetime)) NSString *gfe = SRField(info, @"GfeVersion");
    __attribute__((objc_precise_lifetime)) NSString *url = SRField(launch, @"sessionUrl0");
    if (!url.length || !version.length) { *error = SRError(@"Sunshine did not return a streaming session."); return; }
    SERVER_INFORMATION server;
    LiInitializeServerInformation(&server);
    server.address = host.address.UTF8String;
    server.serverInfoAppVersion = version.UTF8String;
    server.serverInfoGfeVersion = gfe.UTF8String;
    server.serverCodecModeSupport = SRField(info, @"ServerCodecModeSupport").intValue ?: SCM_H264;
    server.rtspSessionUrl = url.UTF8String;
    CONNECTION_LISTENER_CALLBACKS listener = {};
    listener.connectionTerminated = terminated;
    listener.stageFailed = [](int stage, int code) { activeSession->_failedStage = stage; };
    if (getenv("SUNROOF_TRANSPORT_LOG")) listener.logMessage = transportLog;
    DECODER_RENDERER_CALLBACKS video = {};
    video.submitDecodeUnit = submit;
    AUDIO_RENDERER_CALLBACKS sound = {};
    sound.init = openAudio; sound.decodeAndPlaySample = audio; sound.cleanup = closeAudio;
    @synchronized (self) {
        if (_cancelled) return;
        _startingCore = YES;
    }
    activeSession = self;
    int rc = LiStartConnection(&server, &cfg, &listener, &video, &sound, nullptr, 0, nullptr, 0);
    @synchronized (self) { _startingCore = NO; }
    if (!rc) {
        dispatch_async(dispatch_get_main_queue(), ^{ self.inputAvailability(!self.cancelled); });
        dispatch_semaphore_wait(_ended, DISPATCH_TIME_FOREVER);
        dispatch_sync(dispatch_get_main_queue(), ^{ self.inputAvailability(NO); });
        LiStopConnection();
        rc = _endCode;
    }
    activeSession = nil;
    if (!self.cancelled) {
        NSString *stage = _failedStage ? [NSString stringWithUTF8String:LiGetStageName(_failedStage)] : @"Stream";
        *error = SRError([NSString stringWithFormat:@"%@ disconnected (Moonlight %d).", stage, rc]);
    }
}
@end
