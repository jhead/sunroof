#import "DesktopView.h"
#import <IOKit/hidsystem/IOLLEvent.h>
#include <algorithm>
#include <cmath>
#include <set>

// Physical macOS virtual key codes to the Windows virtual keys used by GameStream.
// Keep system-reserved keys and gestures under WindowServer's control.
static const uint8_t vk[128] = {
    'A','S','D','F','H','G','Z','X','C','V',0xe2,'B','Q','W','E','R',
    'Y','T','1','2','3','4','6','5',0xbb,'9','7',0xbd,'8','0',0xdd,'O',
    'U',0xdb,'I','P',0x0d,'L','J',0xde,'K',0xba,0xdc,0xbc,0xbf,'N','M',0xbe,
    0x09,0x20,0xc0,0x08,0,0x1b,0xa3,0xa2,0xa0,0x14,0xa4,0xa2,0xa1,0xa5,0xa3,0,
    0x80,0x6e,0,0x6a,0,0x6b,0,0x90,0,0,0,0x6f,0x0d,0,0x6d,0x81,
    0x82,0xbb,0x60,0x61,0x62,0x63,0x64,0x65,0x66,0x67,0x83,0x68,0x69,0,0,0,
    0x74,0x75,0x76,0x72,0x77,0x78,0,0x7a,0,0x7c,0x7f,0x7d,0,0x79,0x5d,0x7b,
    0,0x7e,0x2d,0x24,0x21,0x2e,0x73,0x23,0x71,0x22,0x70,0x25,0x27,0x28,0x26,0
};
static int extended(unsigned code) {
    return code == 54 || code == 61 || code == 62 || code == 75 || code == 76 ||
        code == 110 || (code >= 114 && code <= 125 && code != 118 && code != 120 && code != 122) || code == 126
        ? MODIFIER_EXTENDED : 0;
}
static int modifiers(NSEventModifierFlags flags) {
    int bits = 0;
    if (flags & NSEventModifierFlagShift) bits |= MODIFIER_SHIFT;
    if (flags & (NSEventModifierFlagControl | NSEventModifierFlagCommand)) bits |= MODIFIER_CTRL;
    if (flags & NSEventModifierFlagOption) bits |= MODIFIER_ALT;
    return bits;
}
static void sendKey(unsigned code, bool down, int mods) {
    LiSendKeyboardEvent((short)(0x8000 | vk[code]), down ? KEY_ACTION_DOWN : KEY_ACTION_UP, mods | extended(code));
}

@implementation SRDesktopView {
    AVSampleBufferDisplayLayer *_displayed, *_incoming;
    NSTextField *_standbyDetail;
    NSStackView *_overlay;
    NSTextField *_title, *_detail;
    NSTrackingArea *_tracking;
    NSCursor *_invisible;
    std::set<unsigned> _keys;
    std::set<int> _buttons;
    NSInteger _macChangeCountAtRemoteCopy;
    NSMutableData *_pasteBytes;
    NSUInteger _pasteOffset;
    NSTimer *_pasteTimer;
    double _scrollX, _scrollY;
}
- (instancetype)initWithFrame:(NSRect)rect {
    if (!(self = [super initWithFrame:rect])) return nil;
    _macChangeCountAtRemoteCopy = -1;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithSRGBRed:.045 green:.055 blue:.065 alpha:1].CGColor;
    NSImage *symbol = [NSImage imageWithSystemSymbolName:@"display" accessibilityDescription:nil];
    NSImageView *icon = [NSImageView imageViewWithImage:symbol];
    icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:34 weight:NSFontWeightLight];
    icon.contentTintColor = [NSColor colorWithSRGBRed:.68 green:.77 blue:.81 alpha:1];
    _title = [NSTextField labelWithString:@""];
    _title.font = [NSFont systemFontOfSize:26 weight:NSFontWeightMedium];
    _title.textColor = NSColor.whiteColor;
    _detail = [NSTextField wrappingLabelWithString:@""];
    _detail.alignment = NSTextAlignmentCenter;
    _detail.preferredMaxLayoutWidth = 420;
    _detail.font = [NSFont systemFontOfSize:14];
    _detail.textColor = [NSColor colorWithWhite:.72 alpha:1];
    _overlay = [NSStackView stackViewWithViews:@[icon, _title, _detail]];
    _overlay.orientation = NSUserInterfaceLayoutOrientationVertical;
    _overlay.alignment = NSLayoutAttributeCenterX;
    _overlay.spacing = 9;
    [_overlay setCustomSpacing:18 afterView:icon];
    _overlay.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_overlay];
    [NSLayoutConstraint activateConstraints:@[
        [_overlay.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_overlay.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_overlay.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-40],
        [_detail.widthAnchor constraintLessThanOrEqualToConstant:420]]];
    _standbyDetail = [NSTextField labelWithString:@""];
    _standbyDetail.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    _standbyDetail.textColor = NSColor.whiteColor;
    _standbyDetail.shadow = [NSShadow new];
    _standbyDetail.hidden = YES;
    _standbyDetail.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_standbyDetail];
    [NSLayoutConstraint activateConstraints:@[
        [_standbyDetail.leadingAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.leadingAnchor constant:24],
        [_standbyDetail.trailingAnchor constraintLessThanOrEqualToAnchor:self.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [_standbyDetail.bottomAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.bottomAnchor constant:-20]]];
    _invisible = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithSize:NSMakeSize(1,1)] hotSpot:NSZeroPoint];
    return self;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)isOpaque { return YES; }
// Keep the previous layer on top while the next decoder primes. AVFoundation
// can preserve its last displayed image while flushing compressed decoder state.
- (void)prepareVideo:(AVSampleBufferDisplayLayer *)layer {
    [_incoming removeFromSuperlayer];
    _incoming = layer;
    layer.videoGravity = _stretchToFill ? AVLayerVideoGravityResize : AVLayerVideoGravityResizeAspect;
    layer.actions = @{@"bounds":NSNull.null, @"position":NSNull.null, @"opacity":NSNull.null,
                      @"contents":NSNull.null, @"onOrderIn":NSNull.null, @"onOrderOut":NSNull.null};
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    layer.frame = self.bounds;
    [self.layer insertSublayer:layer atIndex:0];
    [CATransaction commit];
}
- (void)finishVideo:(AVSampleBufferDisplayLayer *)layer {
    if (_incoming == layer) { [_incoming removeFromSuperlayer]; _incoming = nil; }
    [layer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:(layer != _displayed) completionHandler:nil];
}
- (void)layout {
    [super layout];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _displayed.frame = self.bounds;
    _incoming.frame = self.bounds;
    [CATransaction commit];
}
- (void)showTitle:(NSString *)title detail:(NSString *)detail {
    if (_displayed) {
        _displayed.opacity = .68;
        _standbyDetail.stringValue = detail;
        _standbyDetail.hidden = NO;
        _overlay.hidden = YES;
    } else {
        _title.stringValue = title;
        _detail.stringValue = detail;
        _overlay.hidden = NO;
    }
}
- (void)showVideo {
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    if (_incoming) {
        [_displayed removeFromSuperlayer];
        _displayed = _incoming;
        _incoming = nil;
    }
    _displayed.opacity = 1;
    _standbyDetail.hidden = YES;
    _overlay.hidden = YES;
    [CATransaction commit];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow |
        NSTrackingInVisibleRect | NSTrackingEnabledDuringMouseDrag owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}
- (NSRect)videoRect {
    if (_streamSize.width <= 0 || _streamSize.height <= 0) return NSZeroRect;
    if (_stretchToFill) return self.bounds;
    return AVMakeRectWithAspectRatioInsideRect(_streamSize, self.bounds);
}
- (void)resetCursorRects {
    [super resetCursorRects];
    if (_acceptsRemoteInput) [self addCursorRect:self.videoRect cursor:_usesHostCursor ? _invisible : NSCursor.arrowCursor];
}
- (void)setUsesHostCursor:(BOOL)value { _usesHostCursor = value; [self.window invalidateCursorRectsForView:self]; }
- (void)setAcceptsRemoteInput:(BOOL)value {
    if (value == _acceptsRemoteInput) return;
    if (!value) [self releaseInput];
    _acceptsRemoteInput = value;
    [self.window invalidateCursorRectsForView:self];
    if (value) [self syncPointer];
}
- (void)releaseInput {
    [self endPasteRestoringCommand:NO];
    for (unsigned key : _keys) sendKey(key, false, 0);
    for (int button : _buttons) LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, button);
    _keys.clear(); _buttons.clear(); _scrollX = _scrollY = 0;
}
- (BOOL)sendPosition:(NSPoint)windowPoint clamp:(BOOL)clamp {
    if (!_acceptsRemoteInput) return NO;
    NSPoint point = [self convertPoint:windowPoint fromView:nil];
    NSRect rect = self.videoRect;
    if (NSIsEmptyRect(rect) || (!clamp && !NSPointInRect(point, rect))) return NO;
    double x = std::clamp((point.x - NSMinX(rect)) / rect.size.width, 0., 1.);
    double y = std::clamp((NSMaxY(rect) - point.y) / rect.size.height, 0., 1.);
    constexpr short range = 32767;
    LiSendMousePositionEvent((short)lround(x * (range-1)), (short)lround(y * (range-1)), range, range);
    return YES;
}
- (void)syncPointer { [self sendPosition:self.window.mouseLocationOutsideOfEventStream clamp:NO]; }
- (void)motion:(NSEvent *)event {
    self.activity();
    [self sendPosition:event.locationInWindow clamp:!_buttons.empty()];
}
- (void)mouseMoved:(NSEvent *)e { [self motion:e]; }
- (void)mouseDragged:(NSEvent *)e { [self motion:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self motion:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self motion:e]; }
- (void)button:(NSEvent *)event down:(BOOL)down {
    self.activity();
    static const int buttons[] = {BUTTON_LEFT, BUTTON_RIGHT, BUTTON_MIDDLE, BUTTON_X1, BUTTON_X2};
    if (!_acceptsRemoteInput || event.buttonNumber < 0 || event.buttonNumber >= 5) return;
    int button = buttons[event.buttonNumber];
    if (!down && !_buttons.count(button)) return;
    if (![self sendPosition:event.locationInWindow clamp:!down]) return;
    if (down) [self endPasteRestoringCommand:YES];
    LiSendMouseButtonEvent(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, button);
    if (down) _buttons.insert(button); else _buttons.erase(button);
}
- (void)mouseDown:(NSEvent *)e { [self button:e down:YES]; }
- (void)mouseUp:(NSEvent *)e { [self button:e down:NO]; }
- (void)rightMouseDown:(NSEvent *)e { [self button:e down:YES]; }
- (void)rightMouseUp:(NSEvent *)e { [self button:e down:NO]; }
- (void)otherMouseDown:(NSEvent *)e { [self button:e down:YES]; }
- (void)otherMouseUp:(NSEvent *)e { [self button:e down:NO]; }
- (void)scrollWheel:(NSEvent *)event {
    self.activity();
    if (![self sendPosition:event.locationInWindow clamp:NO]) return;
    double scale = event.hasPreciseScrollingDeltas ? 3.0 : 120.0;
    _scrollX -= event.scrollingDeltaX * scale;
    _scrollY += event.scrollingDeltaY * scale;
    short x = (short)std::clamp(trunc(_scrollX), -32767., 32767.);
    short y = (short)std::clamp(trunc(_scrollY), -32767., 32767.);
    if (x) LiSendHighResHScrollEvent(x);
    if (y) LiSendHighResScrollEvent(y);
    _scrollX -= x; _scrollY -= y;
}
- (void)endPasteRestoringCommand:(BOOL)restore {
    if (!_pasteBytes) return;
    [_pasteTimer invalidate];
    _pasteTimer = nil;
    _pasteBytes = nil;
    _pasteOffset = 0;
    if (restore) {
        for (unsigned code : {54u, 55u}) if (_keys.count(code)) sendKey(code, true, MODIFIER_CTRL);
    }
}
- (void)sendPasteCharacter {
    // Older Sunshine hosts inject all key-downs in one text packet before
    // its key-ups. Send each Unicode scalar separately and pace delivery.
    const uint8_t *bytes = (const uint8_t *)_pasteBytes.bytes;
    NSUInteger end = _pasteOffset + 1;
    while (end < _pasteBytes.length && (bytes[end] & 0xc0) == 0x80) ++end;
    int result = LiSendUtf8TextEvent((const char *)bytes + _pasteOffset, (unsigned)(end - _pasteOffset));
    _pasteOffset = end;
    if (result || end == _pasteBytes.length) [self endPasteRestoringCommand:YES];
    if (result) NSBeep();
}
- (BOOL)pasteMacText {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    if (board.changeCount == _macChangeCountAtRemoteCopy) return NO;
    NSString *text = [board stringForType:NSPasteboardTypeString];
    if (!text.length) return NO;
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8.length) { NSBeep(); return YES; }
    if (!_acceptsRemoteInput) return YES;

    if (_pasteBytes) {
        [_pasteBytes appendData:utf8];
        return YES;
    }
    _pasteBytes = [utf8 mutableCopy];
    for (unsigned code : {54u, 55u}) if (_keys.count(code)) sendKey(code, false, 0);
    [self sendPasteCharacter];
    if (_pasteBytes) {
        _pasteTimer = [NSTimer scheduledTimerWithTimeInterval:.010 repeats:YES block:^(NSTimer *timer) {
            [self sendPasteCharacter];
        }];
    }
    return YES;
}
- (void)key:(NSEvent *)event down:(BOOL)down {
    self.activity();
    unsigned code = event.keyCode;
    if (!_acceptsRemoteInput || code >= 128 || !vk[code]) return;
    NSEventModifierFlags shortcut = event.modifierFlags & (NSEventModifierFlagCommand |
        NSEventModifierFlagControl | NSEventModifierFlagShift | NSEventModifierFlagOption);
    if (down && vk[code] == 'V' && event.isARepeat && !_keys.count(code)) return;
    if (down && vk[code] == 'V' && shortcut == NSEventModifierFlagCommand && !event.isARepeat) {
        if ([self pasteMacText] || !_acceptsRemoteInput) return;
        [self endPasteRestoringCommand:YES];
        // AppKit can consume the key-up for a Command shortcut. Complete
        // the host paste here, even if Command was held before we got focus.
        bool needsControl = !_keys.count(54) && !_keys.count(55) && !_keys.count(59) && !_keys.count(62);
        if (needsControl) sendKey(55, true, MODIFIER_CTRL);
        sendKey(code, true, MODIFIER_CTRL);
        sendKey(code, false, MODIFIER_CTRL);
        if (needsControl) sendKey(55, false, 0);
        return;
    }
    if (down) [self endPasteRestoringCommand:YES];
    if (down && (vk[code] == 'C' || vk[code] == 'X') &&
        (shortcut == NSEventModifierFlagCommand || shortcut == NSEventModifierFlagControl)) {
        _macChangeCountAtRemoteCopy = NSPasteboard.generalPasteboard.changeCount;
    }
    if (!down && !_keys.count(code)) return;
    if (down) _keys.insert(code); else _keys.erase(code);
    sendKey(code, down, modifiers(event.modifierFlags));
}
- (void)keyDown:(NSEvent *)e { [self key:e down:YES]; }
- (void)keyUp:(NSEvent *)e { [self key:e down:NO]; }
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (_acceptsRemoteInput && e.type == NSEventTypeKeyDown) { [self key:e down:YES]; return YES; }
    return [super performKeyEquivalent:e];
}
- (void)flagsChanged:(NSEvent *)event {
    self.activity();
    if (!_acceptsRemoteInput) return;
    unsigned code = event.keyCode;
    BOOL command = code == 54 || code == 55;
    if (!command) [self endPasteRestoringCommand:YES];
    if (code == 57) {
        sendKey(code, true, 0); sendKey(code, false, 0);
        return;
    }
    NSUInteger bit;
    switch (code) {
        case 54: bit = NX_DEVICERCMDKEYMASK; break;
        case 55: bit = NX_DEVICELCMDKEYMASK; break;
        case 56: bit = NX_DEVICELSHIFTKEYMASK; break;
        case 58: bit = NX_DEVICELALTKEYMASK; break;
        case 59: bit = NX_DEVICELCTLKEYMASK; break;
        case 60: bit = NX_DEVICERSHIFTKEYMASK; break;
        case 61: bit = NX_DEVICERALTKEYMASK; break;
        case 62: bit = NX_DEVICERCTLKEYMASK; break;
        default: return;
    }
    BOOL down = (event.modifierFlags & bit) != 0;
    if (down == (_keys.count(code) != 0)) return;
    if (down) _keys.insert(code); else _keys.erase(code);
    if (command && _pasteBytes) return;
    // Command and Control can represent the same remote control key.
    for (unsigned other : _keys) if (other != code && vk[other] == vk[code]) return;
    sendKey(code, down, modifiers(event.modifierFlags));
}
@end
