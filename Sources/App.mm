#import <AppKit/AppKit.h>
#import <ServiceManagement/ServiceManagement.h>
#import <CoreServices/CoreServices.h>
#import "DesktopView.h"
#import "Session.h"
#import <IOKit/graphics/IOGraphicsTypes.h>
#include <algorithm>

// macOS can render a scaled Retina desktop larger than the physical panel.
static CGSize desktopPixels(NSView *view) {
    NSScreen *screen = view.window.screen;
    NSSize backing = [view convertRectToBacking:view.bounds].size;
    CGFloat scale = 1;
    NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
    if (number && screen.frame.size.width > 0) {
        NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes:@YES};
        NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(number.unsignedIntValue, (__bridge CFDictionaryRef)options));
        for (id object in modes) {
            CGDisplayModeRef mode = (__bridge CGDisplayModeRef)object;
            if (!(CGDisplayModeGetIOFlags(mode) & kDisplayModeNativeFlag)) continue;
            CGFloat nativeWidth = CGDisplayModeGetPixelWidth(mode);
            if (nativeWidth > 0) scale = MIN(1., nativeWidth / (screen.frame.size.width * screen.backingScaleFactor));
            break;
        }
    }
    // H.264 encoders commonly cap each dimension at 4096. Preserve aspect on
    // very large external displays as well as in scaled Retina modes.
    scale = MIN(scale, 4096. / MAX(1., MAX(backing.width, backing.height)));
    return CGSizeMake(MAX(2., 2. * round(backing.width * scale / 2.)),
                      MAX(2., 2. * round(backing.height * scale / 2.)));
}

static NSString *loginStatusText() {
    switch (SMAppService.mainAppService.status) {
        case SMAppServiceStatusEnabled: return @"enabled";
        case SMAppServiceStatusRequiresApproval: return @"requires approval";
        case SMAppServiceStatusNotRegistered: return @"not registered";
        default: return @"unavailable";
    }
}
static const NSTimeInterval idleSeconds = 300;
static const NSTimeInterval awayGrace = 60;

@interface SRWindow : NSWindow
- (void)enterDesktopSpace;
@property(nonatomic) BOOL transitioning;
@end
@implementation SRWindow
- (void)enterDesktopSpace {
    if (_transitioning || (self.styleMask & NSWindowStyleMaskFullScreen)) return;
    _transitioning = YES;
    [super toggleFullScreen:nil];
}
// Escape during a reconnect and duplicate reopen events must never dismantle
// the fullscreen Space. The menu-bar Quit action is the explicit way out.
- (void)cancelOperation:(id)sender {}
- (void)toggleFullScreen:(id)sender { [self enterDesktopSpace]; }
- (void)sendEvent:(NSEvent *)event {
    // AppKit normally handles Command-key equivalents before its responder chain.
    // Route delivered key events as pairs, including Command-key releases.
    SRDesktopView *view = (SRDesktopView *)self.contentView;
    if (self.keyWindow && self.firstResponder == view && view.acceptsRemoteInput) {
        if (event.type == NSEventTypeKeyDown) { [view keyDown:event]; return; }
        if (event.type == NSEventTypeKeyUp) { [view keyUp:event]; return; }
    }
    [super sendEvent:event];
}
@end

@interface SRApp : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate>
@end
@implementation SRApp {
    SRWindow *_window;
    SRDesktopView *_desktop;
    NSStatusItem *_status;
    NSMenuItem *_stateItem, *_cursorItem, *_matchItem, *_fillItem, *_idleItem, *_loginItem;
    SRSession *_session;
    NSString *_hostName;
    NSRunningApplication *_returnTo;
    NSTimer *_awayTimer, *_idleTimer, *_retryTimer, *_pictureTimer;
    NSTimeInterval _lastActivity;
    unsigned _failures;
    BOOL _ready, _visible, _idle, _coreReady, _picture, _pictureTimeout, _sleep, _screensOff, _locked, _otherUser, _quitting;
}
- (NSMenuItem *)add:(NSString *)title action:(SEL)action menu:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}
- (void)buildMenus {
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _status.button.image = [NSImage imageWithSystemSymbolName:@"rectangle.on.rectangle" accessibilityDescription:@"Sunroof"];
    _status.button.toolTip = @"Sunroof";
    NSMenu *menu = [NSMenu new]; menu.delegate = self;
    _stateItem = [self add:@"Sunroof" action:nil menu:menu];
    [self add:@"Show Remote Desktop" action:@selector(reveal:) menu:menu];
    [menu addItem:NSMenuItem.separatorItem];
    _cursorItem = [self add:@"Use Mac Pointer" action:@selector(toggleCursor:) menu:menu];
    NSMenuItem *sizing = [menu addItemWithTitle:@"Display Mode" action:nil keyEquivalent:@""];
    sizing.submenu = [[NSMenu alloc] initWithTitle:@"Display Mode"];
    sizing.submenu.delegate = self;
    _matchItem = [self add:@"Match Mac Display" action:@selector(selectSize:) menu:sizing.submenu];
    _fillItem = [self add:@"Stretch Host Desktop to Fill" action:@selector(selectSize:) menu:sizing.submenu];
    _idleItem = [self add:@"Pause After 5 Minutes Idle" action:@selector(toggleIdle:) menu:menu];
    _loginItem = [self add:@"Open at Login" action:@selector(toggleLogin:) menu:menu];
    [menu addItem:NSMenuItem.separatorItem];
    [self add:@"Quit Sunroof" action:@selector(quit:) menu:menu];
    _status.menu = menu;
    NSMenu *bar = [NSMenu new];
    NSMenuItem *root = [bar addItemWithTitle:@"Sunroof" action:nil keyEquivalent:@""];
    root.submenu = [[NSMenu alloc] initWithTitle:@"Sunroof"];
    [self add:@"Show Remote Desktop" action:@selector(reveal:) menu:root.submenu];
    [self add:@"Quit Sunroof" action:@selector(quit:) menu:root.submenu];
    NSApp.mainMenu = bar;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    _cursorItem.state = !_desktop.usesHostCursor;
    BOOL fill = [NSUserDefaults.standardUserDefaults boolForKey:@"stretchHostDesktop"];
    _matchItem.state = !fill; _fillItem.state = fill;
    _idleItem.state = ![NSUserDefaults.standardUserDefaults boolForKey:@"stayConnectedWhileIdle"];
    SMAppServiceStatus status = SMAppService.mainAppService.status;
    _loginItem.state = status == SMAppServiceStatusEnabled;
    _loginItem.title = status == SMAppServiceStatusRequiresApproval ? @"Approve Open at Login…" : @"Open at Login";
}
- (void)selectSize:(NSMenuItem *)sender {
    BOOL fill = sender == _fillItem;
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if ([prefs boolForKey:@"stretchHostDesktop"] == fill) return;
    [prefs setBool:fill forKey:@"stretchHostDesktop"];
    [self stop];
    [self activity];
    [self connectIfNeeded];
}
- (void)toggleCursor:(id)sender {
    _desktop.usesHostCursor = !_desktop.usesHostCursor;
    [NSUserDefaults.standardUserDefaults setBool:_desktop.usesHostCursor forKey:@"useHostCursor"];
}
- (void)toggleIdle:(id)sender {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setBool:![prefs boolForKey:@"stayConnectedWhileIdle"] forKey:@"stayConnectedWhileIdle"];
    [_idleTimer invalidate]; _idleTimer = nil;
    [self activity];
    [self armIdleTimer];
}
- (void)toggleLogin:(id)sender {
    SMAppService *service = SMAppService.mainAppService;
    if (service.status == SMAppServiceStatusRequiresApproval) { [SMAppService openSystemSettingsLoginItems]; return; }
    NSError *error = nil;
    if (service.status == SMAppServiceStatusEnabled) [service unregisterAndReturnError:&error];
    else [service registerAndReturnError:&error];
    if (error) [NSApp presentError:error];
}
- (void)quit:(id)sender { [NSApp terminate:nil]; }
- (void)reveal:(id)sender {
    [NSApp activate];
    if (!_window.keyWindow && !_window.transitioning) [_window makeKeyAndOrderFront:nil];
    [self activity];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    [self reveal:nil]; return NO;
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSString *name = [SRHost pairedHost:nil].name;
    _hostName = name ?: @"Remote desktop";
    NSAppleEventDescriptor *event = NSAppleEventManager.sharedAppleEventManager.currentAppleEvent;
    BOOL login = [event paramDescriptorForKeyword:keyAEPropData].enumCodeValue == keyAELaunchedAsLogInItem;
    if (login) {
        _returnTo = NSWorkspace.sharedWorkspace.frontmostApplication;
        if (!_returnTo || _returnTo.processIdentifier == NSProcessInfo.processInfo.processIdentifier)
            _returnTo = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.finder"].firstObject;
    }
    [self buildMenus];
    NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    _window = [[SRWindow alloc] initWithContentRect:screen.frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
        backing:NSBackingStoreBuffered defer:NO screen:screen];
    _window.titleVisibility = NSWindowTitleHidden;
    _window.titlebarAppearsTransparent = YES;
    _window.animationBehavior = NSWindowAnimationBehaviorNone;
    _window.backgroundColor = NSColor.blackColor;
    _window.title = [NSString stringWithFormat:@"%@ — Sunroof", _hostName];
    _window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _window.tabbingMode = NSWindowTabbingModeDisallowed;
    _window.releasedWhenClosed = NO;
    _window.restorable = NO;
    _window.acceptsMouseMovedEvents = YES;
    _window.delegate = self;
    _desktop = [[SRDesktopView alloc] initWithFrame:_window.contentView.bounds];
    _desktop.usesHostCursor = [NSUserDefaults.standardUserDefaults boolForKey:@"useHostCursor"];
    __weak SRApp *weakSelf = self;
    _desktop.activity = ^{ [weakSelf activity]; };
    _window.contentView = _desktop;
    [_window makeFirstResponder:_desktop];
    [self status:@"Opening desktop…"];
    [self observeEnvironment];
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    SMAppServiceStatus loginStatus = SMAppService.mainAppService.status;
    if (![prefs boolForKey:@"offeredLogin"] && loginStatus != SMAppServiceStatusEnabled && loginStatus != SMAppServiceStatusRequiresApproval) {
        NSError *error = nil;
        if ([SMAppService.mainAppService registerAndReturnError:&error]) [prefs setBool:YES forKey:@"offeredLogin"];
        else NSLog(@"Login item: %@", error.localizedDescription);
    }
    NSLog(@"Open at Login: %@", loginStatusText());
    [_window setFrame:screen.frame display:NO];
    [NSApp activate];
    [_window makeKeyAndOrderFront:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_window enterDesktopSpace]; });
}
- (void)observeEnvironment {
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSString *name in @[NSWorkspaceActiveSpaceDidChangeNotification, NSWorkspaceWillSleepNotification,
         NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidSleepNotification, NSWorkspaceScreensDidWakeNotification,
         NSWorkspaceSessionDidResignActiveNotification, NSWorkspaceSessionDidBecomeActiveNotification]) {
        [workspace addObserver:self selector:@selector(environment:) name:name object:nil];
    }
    for (NSString *name in @[@"com.apple.screenIsLocked", @"com.apple.screenIsUnlocked"]) {
        [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(environment:) name:name object:nil
            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    }
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    _locked = [session[@"CGSSessionScreenIsLocked"] boolValue];
    _otherUser = session && ![session[(__bridge NSString *)kCGSessionOnConsoleKey] boolValue];
}
- (void)environment:(NSNotification *)note {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ [self environment:note]; }); return; }
    NSString *name = note.name;
    if ([name isEqual:NSWorkspaceWillSleepNotification]) _sleep = YES;
    if ([name isEqual:NSWorkspaceDidWakeNotification]) _sleep = NO;
    if ([name isEqual:NSWorkspaceScreensDidSleepNotification]) _screensOff = YES;
    if ([name isEqual:NSWorkspaceScreensDidWakeNotification]) _screensOff = NO;
    if ([name isEqual:NSWorkspaceSessionDidResignActiveNotification]) _otherUser = YES;
    if ([name isEqual:NSWorkspaceSessionDidBecomeActiveNotification]) _otherUser = NO;
    if ([name isEqual:@"com.apple.screenIsLocked"]) _locked = YES;
    if ([name isEqual:@"com.apple.screenIsUnlocked"]) _locked = NO;
    [self reconcile];
}
- (void)windowDidEnterFullScreen:(NSNotification *)n {
    _window.transitioning = NO;
    _ready = YES;
    if (_returnTo) { [_returnTo activateWithOptions:0]; _returnTo = nil; }
    [self reconcile];
}
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window { _window.transitioning = NO; _ready = YES; [self reconcile]; }
- (void)windowDidExitFullScreen:(NSNotification *)n {
    _window.transitioning = NO;
    if (!_quitting) dispatch_async(dispatch_get_main_queue(), ^{ [self->_window enterDesktopSpace]; });
}
- (void)windowDidChangeOcclusionState:(NSNotification *)n { [self reconcile]; }
- (void)windowDidBecomeKey:(NSNotification *)n { [self reconcile]; }
- (void)windowDidResignKey:(NSNotification *)n { [self reconcile]; }
- (void)applicationDidBecomeActive:(NSNotification *)n { [self reconcile]; }
- (void)applicationDidResignActive:(NSNotification *)n { [self reconcile]; }
- (void)applicationDidHide:(NSNotification *)n { [self reconcile]; }
- (void)applicationDidUnhide:(NSNotification *)n { [self reconcile]; }
- (void)status:(NSString *)detail {
    [_desktop showTitle:_hostName detail:detail];
    _stateItem.title = [NSString stringWithFormat:@"%@ · %@", _hostName, detail];
}
- (void)updateInput {
    _desktop.acceptsRemoteInput = _visible && !_idle && _coreReady && _picture && !_session.cancelled &&
        NSApp.active && _window.keyWindow;
}
- (void)activity {
    _lastActivity = NSProcessInfo.processInfo.systemUptime;
    if (_idle && _visible) {
        _idle = NO;
        [self armIdleTimer];
        [self connectIfNeeded];
    }
}
- (void)armIdleTimer {
    if (!_visible || _idle || _idleTimer || [NSUserDefaults.standardUserDefaults boolForKey:@"stayConnectedWhileIdle"]) return;
    NSTimeInterval remaining = idleSeconds - (NSProcessInfo.processInfo.systemUptime - _lastActivity);
    _idleTimer = [NSTimer scheduledTimerWithTimeInterval:MAX(.1, remaining) repeats:NO block:^(NSTimer *timer) {
        self->_idleTimer = nil;
        if (NSProcessInfo.processInfo.systemUptime - self->_lastActivity < idleSeconds) { [self armIdleTimer]; return; }
        self->_idle = YES;
        [self stop];
        [self status:@"Move the pointer to resume."];
    }];
}
- (void)reconcile {
    if (!_ready || _quitting) return;
    BOOL unavailable = _sleep || _screensOff || _locked || _otherUser;
    BOOL visible = !unavailable && !NSApp.hidden && _window.visible && _window.onActiveSpace &&
        (_window.occlusionState & NSWindowOcclusionStateVisible);
    if (visible != _visible) {
        _visible = visible;
        _idle = NO; _failures = 0;
        [_awayTimer invalidate]; _awayTimer = nil;
        [_retryTimer invalidate]; _retryTimer = nil;
        [_idleTimer invalidate]; _idleTimer = nil;
        _session.media.muted = !visible;
        if (visible) {
            [self activity];
            [self armIdleTimer];
            [self connectIfNeeded];
        } else if (_session && !unavailable) {
            _awayTimer = [NSTimer scheduledTimerWithTimeInterval:awayGrace repeats:NO block:^(NSTimer *timer) {
                self->_awayTimer = nil;
                if (!self->_visible) [self stop];
            }];
        }
    }
    if (unavailable) [self stop];
    [self updateInput];
}
- (void)stop {
    [_retryTimer invalidate]; _retryTimer = nil;
    [_pictureTimer invalidate]; _pictureTimer = nil;
    _desktop.acceptsRemoteInput = NO;
    _session.media.muted = YES;
    [_session cancel];
    if (!_idle) [self status:@"On standby"];
}
- (void)retry:(NSString *)reason {
    if (!_visible || _idle || _quitting) return;
    NSTimeInterval delay = MIN(15u, 1u << MIN(_failures, 4u));
    ++_failures;
    [self status:[NSString stringWithFormat:@"%@  Retrying in %.0f s.", reason, delay]];
    _retryTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        self->_retryTimer = nil; [self connectIfNeeded];
    }];
}
- (void)connectIfNeeded {
    if (!_visible || _idle || _session || _retryTimer || _quitting) return;
    NSError *error = nil;
    SRHost *host = [SRHost pairedHost:&error];
    if (!host) { [self retry:error.localizedDescription]; return; }
    _desktop.stretchToFill = [NSUserDefaults.standardUserDefaults boolForKey:@"stretchHostDesktop"];
    if (!_desktop.stretchToFill) {
        // Only negotiate after the fullscreen transition. Moving between Spaces
        // never changes the live window or its negotiated resolution.
        CGSize size = desktopPixels(_desktop);
        double relativeArea = size.width * size.height / MAX(1., (double)host.width * host.height);
        host.bitrate = (NSInteger)std::clamp(host.bitrate * relativeArea, 2000., 150000.);
        host.width = (NSInteger)size.width; host.height = (NSInteger)size.height;
    }
    _hostName = host.name;
    [self status:@"Connecting…"];
    SRSession *attempt = [SRSession new];
    __weak SRSession *weakAttempt = attempt;
    _session = attempt; _coreReady = NO; _picture = NO; _pictureTimeout = NO;
    [_desktop prepareVideo:attempt.media.display];
    attempt.inputAvailability = ^(BOOL ready) {
        self->_coreReady = ready;
        [self updateInput];
        if (ready && !self->_picture) {
            self->_pictureTimer = [NSTimer scheduledTimerWithTimeInterval:12 repeats:NO block:^(NSTimer *timer) {
                self->_pictureTimer = nil;
                if (!self->_picture) { self->_pictureTimeout = YES; [weakAttempt cancel]; }
            }];
        }
    };
    attempt.media.firstFrame = ^(CGSize dimensions) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session != weakAttempt || self->_session.cancelled) return;
            self->_desktop.streamSize = dimensions;
            [self watchFirstPicture:weakAttempt];
        });
    };
    attempt.finished = ^(NSString *reason) {
        BOOL cancelled = self->_session.cancelled;
        [self->_pictureTimer invalidate]; self->_pictureTimer = nil;
        self->_desktop.acceptsRemoteInput = NO;
        self->_coreReady = NO; self->_picture = NO;
        [self->_desktop finishVideo:self->_session.media.display];
        self->_session = nil;
        if (self->_quitting) { [NSApp replyToApplicationShouldTerminate:YES]; return; }
        if (!self->_visible || self->_idle) { [self status:self->_idle ? @"Move the pointer to resume." : @"On standby"]; return; }
        if (self->_pictureTimeout) [self retry:@"Waiting for a decodable video frame."];
        else if (cancelled) [self connectIfNeeded]; else [self retry:reason];
    };
    [attempt start:host];
}
- (void)watchFirstPicture:(SRSession *)attempt {
    if (!attempt || attempt != _session || attempt.cancelled) return;
    if (!attempt.media.display.readyForDisplay) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC * 35), dispatch_get_main_queue(), ^{
            [self watchFirstPicture:attempt];
        });
        return;
    }
    _picture = YES; _failures = 0;
    [_pictureTimer invalidate]; _pictureTimer = nil;
    [_desktop showVideo];
    _stateItem.title = [NSString stringWithFormat:@"%@ · Connected", _hostName];
    NSLog(@"%@ desktop displayed (%.0f × %.0f)", _hostName, _desktop.streamSize.width, _desktop.streamSize.height);
    [self updateInput];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    _quitting = YES;
    [self stop];
    return _session ? NSTerminateLater : NSTerminateNow;
}
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--login-status")) {
            puts(loginStatusText().UTF8String);
            return 0;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) SRApp *delegate = [SRApp new];
        NSApp.delegate = delegate;
        [NSApp run];
        (void)delegate;
    }
    return 0;
}
