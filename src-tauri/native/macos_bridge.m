#import "macos_bridge.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ============================================================================
// Non-Activating NSPanel Subclass for Zero-Focus-Steal Overlay
// ============================================================================

@interface LTNonActivatingPanel : NSPanel
@end

@implementation LTNonActivatingPanel
- (BOOL)canBecomeKeyWindow {
    return NO;
}
- (BOOL)canBecomeMainWindow {
    return NO;
}
- (BOOL)_preventsActivation {
    return YES;
}
@end

// ============================================================================
// Helpers: String Allocation & Screen Coordinate Mapping
// ============================================================================

static char *lt_strdup_ns(NSString *str) {
    if (!str) return NULL;
    const char *utf8 = [str UTF8String];
    if (!utf8) return NULL;
    size_t len = strlen(utf8);
    char *copy = (char *)malloc(len + 1);
    if (copy) {
        memcpy(copy, utf8, len + 1);
    }
    return copy;
}

static char *lt_json_encode(NSDictionary *dict) {
    if (!dict) return NULL;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (!data || err) return NULL;
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return lt_strdup_ns(json);
}

void lt_macos_free_string(char *ptr) {
    if (ptr) {
        free(ptr);
    }
}

void lt_macos_free_bytes(uint8_t *ptr) {
    if (ptr) {
        free(ptr);
    }
}

static CGFloat lt_primary_screen_height(void) {
    CGRect bounds = CGDisplayBounds(CGMainDisplayID());
    return bounds.size.height > 0 ? bounds.size.height : 900.0;
}

// Convert AppKit bottom-left point -> unified top-left CG/AX point
static CGPoint lt_appkit_to_topleft(NSPoint pt) {
    CGFloat primaryH = lt_primary_screen_height();
    return CGPointMake(pt.x, primaryH - pt.y);
}

// Convert top-left rect -> AppKit bottom-left rect (for NSWindow setFrame:)
static NSRect lt_topleft_rect_to_appkit(double x, double y, double w, double h) {
    CGFloat primaryH = lt_primary_screen_height();
    return NSMakeRect(x, primaryH - y - h, w, h);
}

// ============================================================================
// Global Input Monitor (Modifiers, Double-Tap, Pointer, Hotkeys)
// ============================================================================

#define LT_MOD_CTRL  (1u << 0)
#define LT_MOD_ALT   (1u << 1)
#define LT_MOD_SHIFT (1u << 2)
#define LT_MOD_META  (1u << 3)

static lt_input_event_cb g_input_cb = NULL;
static int32_t g_trigger_modifier = 0; // 0=AltOrOption, 1=LeftOption, 2=RightOption, 3=Control
static bool g_double_tap_enabled = true;
static uint32_t g_selection_mods = (LT_MOD_ALT | LT_MOD_META);
static int32_t g_selection_keycode = kVK_ANSI_T;
static uint32_t g_capture_mods = (LT_MOD_CTRL | LT_MOD_META);
static int32_t g_capture_keycode = kVK_ANSI_S;
static bool g_shortcut_recording = false;

static bool g_trigger_down = false;
static bool g_sentence_mod_down = false;
static bool g_left_opt_down = false;
static bool g_right_opt_down = false;
static bool g_left_ctrl_down = false;
static bool g_right_ctrl_down = false;
static bool g_other_key_during_tap = false;
static bool g_chord_poisoned = false;
static const int64_t kLTSyntheticEventMagic = 0x4C54524E53594E43LL; // 'LTRNSYNC'
static volatile CFAbsoluteTime g_ignore_synthetic_c_until = 0.0;
static CFAbsoluteTime g_last_tap_release_time = 0.0;
static CGPoint g_tap_press_point = {0, 0};
static CFAbsoluteTime g_tap_press_time = 0.0;
static uint32_t g_PopupWindowNumber = 0;
static id g_global_key_monitor = nil;
static id g_global_mouse_monitor = nil;
static id g_local_event_monitor = nil;
static id g_activity_token = nil;
static EventHandlerRef g_carbon_hotkey_handler = NULL;
static EventHotKeyRef g_selection_hotkey_ref = NULL;
static EventHotKeyRef g_capture_hotkey_ref = NULL;
static bool g_selection_hotkey_registered = false;
static bool g_capture_hotkey_registered = false;
// Device-dependent modifier masks in CGEventFlags / NSEventModifierFlags
#ifndef NX_DEVICELALTKEYMASK
#define NX_DEVICELALTKEYMASK 0x00000020
#define NX_DEVICERALTKEYMASK 0x00000040
#define NX_DEVICELCTLKEYMASK 0x00000001
#define NX_DEVICERCTLKEYMASK 0x00002000
#endif

static void lt_emit_event(NSDictionary *payload) {
    if (!g_input_cb) return;
    char *json = lt_json_encode(payload);
    if (json) {
        g_input_cb(json);
        free(json);
    }
}

static CGPoint lt_current_topleft_pointer(void) {
    CGEventRef ev = CGEventCreate(NULL);
    if (ev) {
        CGPoint loc = CGEventGetLocation(ev);
        CFRelease(ev);
        return loc;
    }
    return lt_appkit_to_topleft([NSEvent mouseLocation]);
}

void lt_macos_get_pointer(double *out_x, double *out_y) {
    CGPoint pt = lt_current_topleft_pointer();
    if (out_x) *out_x = pt.x;
    if (out_y) *out_y = pt.y;
}

void lt_macos_get_monitor_bounds(double x, double y, double *out_x, double *out_y, double *out_w, double *out_h) {
    CGPoint pt = CGPointMake(x, y);
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) == kCGErrorSuccess && count > 0) {
        CGDirectDisplayID displays[32];
        uint32_t cap = count > 32 ? 32 : count;
        if (CGGetActiveDisplayList(cap, displays, &cap) == kCGErrorSuccess) {
            for (uint32_t i = 0; i < cap; i++) {
                CGRect b = CGDisplayBounds(displays[i]);
                if (CGRectContainsPoint(b, pt)) {
                    *out_x = b.origin.x;
                    *out_y = b.origin.y;
                    *out_w = b.size.width;
                    *out_h = b.size.height;
                    return;
                }
            }
        }
    }
    CGRect mainB = CGDisplayBounds(CGMainDisplayID());
    *out_x = mainB.origin.x;
    *out_y = mainB.origin.y;
    *out_w = mainB.size.width;
    *out_h = mainB.size.height;
}

static void lt_sync_modifier_keycodes(unsigned short keyCode, NSEventModifierFlags flags) {
    bool optAny = (flags & NSEventModifierFlagOption) != 0;
    bool ctrlAny = (flags & NSEventModifierFlagControl) != 0;

    if (!optAny) {
        g_left_opt_down = false;
        g_right_opt_down = false;
    } else if ((flags & (NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)) != 0) {
        // Read IOKit hardware left/right Option bits directly so missed events never invert toggle state
        g_left_opt_down = (flags & NX_DEVICELALTKEYMASK) != 0;
        g_right_opt_down = (flags & NX_DEVICERALTKEYMASK) != 0;
    } else {
        if (keyCode == kVK_Option) { // 58
            g_left_opt_down = true;
        } else if (keyCode == kVK_RightOption) { // 61
            g_right_opt_down = true;
        }
    }

    if (!ctrlAny) {
        g_left_ctrl_down = false;
        g_right_ctrl_down = false;
    } else if ((flags & (NX_DEVICELCTLKEYMASK | NX_DEVICERCTLKEYMASK)) != 0) {
        g_left_ctrl_down = (flags & NX_DEVICELCTLKEYMASK) != 0;
        g_right_ctrl_down = (flags & NX_DEVICERCTLKEYMASK) != 0;
    } else {
        if (keyCode == kVK_Control) { // 59
            g_left_ctrl_down = true;
        } else if (keyCode == kVK_RightControl) { // 62
            g_right_ctrl_down = true;
        }
    }
}

static bool lt_is_trigger_active(NSEventModifierFlags flags) {
    bool optAny = (flags & NSEventModifierFlagOption) != 0;
    switch (g_trigger_modifier) {
        case 1: // LeftOption
            return optAny && (g_left_opt_down || ((flags & NX_DEVICELALTKEYMASK) != 0));
        case 2: // RightOption
            return optAny && (g_right_opt_down || ((flags & NX_DEVICERALTKEYMASK) != 0));
        case 3: // Control
            return (flags & NSEventModifierFlagControl) != 0;
        case 0: // AltOrOption
        default:
            return optAny;
    }
}

static bool lt_is_sentence_mod_active(NSEventModifierFlags flags) {
    if (g_trigger_modifier == 3) {
        // When Control is primary trigger, Option acts as sentence modifier
        return (flags & NSEventModifierFlagOption) != 0;
    }
    return (flags & NSEventModifierFlagControl) != 0;
}

static int32_t lt_keycode_for_name(const char *name) {
    if (!name || name[0] == '\0') return -1;
    if (name[1] == '\0') {
        switch (name[0]) {
            case 'A': return kVK_ANSI_A;
            case 'B': return kVK_ANSI_B;
            case 'C': return kVK_ANSI_C;
            case 'D': return kVK_ANSI_D;
            case 'E': return kVK_ANSI_E;
            case 'F': return kVK_ANSI_F;
            case 'G': return kVK_ANSI_G;
            case 'H': return kVK_ANSI_H;
            case 'I': return kVK_ANSI_I;
            case 'J': return kVK_ANSI_J;
            case 'K': return kVK_ANSI_K;
            case 'L': return kVK_ANSI_L;
            case 'M': return kVK_ANSI_M;
            case 'N': return kVK_ANSI_N;
            case 'O': return kVK_ANSI_O;
            case 'P': return kVK_ANSI_P;
            case 'Q': return kVK_ANSI_Q;
            case 'R': return kVK_ANSI_R;
            case 'S': return kVK_ANSI_S;
            case 'T': return kVK_ANSI_T;
            case 'U': return kVK_ANSI_U;
            case 'V': return kVK_ANSI_V;
            case 'W': return kVK_ANSI_W;
            case 'X': return kVK_ANSI_X;
            case 'Y': return kVK_ANSI_Y;
            case 'Z': return kVK_ANSI_Z;
            case '0': return kVK_ANSI_0;
            case '1': return kVK_ANSI_1;
            case '2': return kVK_ANSI_2;
            case '3': return kVK_ANSI_3;
            case '4': return kVK_ANSI_4;
            case '5': return kVK_ANSI_5;
            case '6': return kVK_ANSI_6;
            case '7': return kVK_ANSI_7;
            case '8': return kVK_ANSI_8;
            case '9': return kVK_ANSI_9;
            default: break;
        }
    }
    if (strcmp(name, "F1") == 0) return kVK_F1;
    if (strcmp(name, "F2") == 0) return kVK_F2;
    if (strcmp(name, "F3") == 0) return kVK_F3;
    if (strcmp(name, "F4") == 0) return kVK_F4;
    if (strcmp(name, "F5") == 0) return kVK_F5;
    if (strcmp(name, "F6") == 0) return kVK_F6;
    if (strcmp(name, "F7") == 0) return kVK_F7;
    if (strcmp(name, "F8") == 0) return kVK_F8;
    if (strcmp(name, "F9") == 0) return kVK_F9;
    if (strcmp(name, "F10") == 0) return kVK_F10;
    if (strcmp(name, "F11") == 0) return kVK_F11;
    if (strcmp(name, "F12") == 0) return kVK_F12;
    if (strcmp(name, "SPACE") == 0) return kVK_Space;
    if (strcmp(name, "GRAVE") == 0) return kVK_ANSI_Grave;
    if (strcmp(name, "MINUS") == 0) return kVK_ANSI_Minus;
    if (strcmp(name, "EQUAL") == 0) return kVK_ANSI_Equal;
    if (strcmp(name, "BRACKETLEFT") == 0) return kVK_ANSI_LeftBracket;
    if (strcmp(name, "BRACKETRIGHT") == 0) return kVK_ANSI_RightBracket;
    if (strcmp(name, "BACKSLASH") == 0) return kVK_ANSI_Backslash;
    if (strcmp(name, "SEMICOLON") == 0) return kVK_ANSI_Semicolon;
    if (strcmp(name, "QUOTE") == 0) return kVK_ANSI_Quote;
    if (strcmp(name, "COMMA") == 0) return kVK_ANSI_Comma;
    if (strcmp(name, "PERIOD") == 0) return kVK_ANSI_Period;
    if (strcmp(name, "SLASH") == 0) return kVK_ANSI_Slash;
    return -1;
}

static uint32_t lt_active_mod_mask(NSEventModifierFlags flags) {
    uint32_t mask = 0;
    if ((flags & NSEventModifierFlagControl) != 0) mask |= LT_MOD_CTRL;
    if ((flags & NSEventModifierFlagOption) != 0)  mask |= LT_MOD_ALT;
    if ((flags & NSEventModifierFlagShift) != 0)   mask |= LT_MOD_SHIFT;
    if ((flags & NSEventModifierFlagCommand) != 0) mask |= LT_MOD_META;
    return mask;
}
static UInt32 lt_to_carbon_mods(uint32_t mods) {
    UInt32 out = 0;
    if (mods & LT_MOD_CTRL) out |= controlKey;
    if (mods & LT_MOD_ALT) out |= optionKey;
    if (mods & LT_MOD_SHIFT) out |= shiftKey;
    if (mods & LT_MOD_META) out |= cmdKey;
    return out;
}

static OSStatus lt_carbon_hotkey_callback(EventHandlerCallRef nextHandler, EventRef event, void *userData) {
    (void)nextHandler;
    (void)userData;
    if (g_shortcut_recording || GetEventKind(event) != kEventHotKeyPressed) {
        return eventNotHandledErr;
    }
    EventHotKeyID hkId;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof(hkId), NULL, &hkId) != noErr) {
        return eventNotHandledErr;
    }
    if (hkId.signature != 'LTRN') {
        return eventNotHandledErr;
    }

    g_other_key_during_tap = true;
    g_chord_poisoned = true;
    g_last_tap_release_time = 0.0;
    if (g_trigger_down) {
        g_trigger_down = false;
        g_sentence_mod_down = false;
    }

    CGPoint pt = lt_current_topleft_pointer();
    if (hkId.id == 1) {
        lt_emit_event(@{
            @"kind": @"shortcutSelection",
            @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
        });
        return noErr;
    }
    if (hkId.id == 2) {
        lt_emit_event(@{ @"kind": @"shortcutCapture" });
        return noErr;
    }
    return eventNotHandledErr;
}

static void lt_sync_carbon_hotkeys_on_main(void) {
    if (!g_carbon_hotkey_handler) {
        EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
        InstallApplicationEventHandler(&lt_carbon_hotkey_callback, 1, &spec, NULL, &g_carbon_hotkey_handler);
    }
    if (g_selection_hotkey_ref) {
        UnregisterEventHotKey(g_selection_hotkey_ref);
        g_selection_hotkey_ref = NULL;
    }
    if (g_capture_hotkey_ref) {
        UnregisterEventHotKey(g_capture_hotkey_ref);
        g_capture_hotkey_ref = NULL;
    }
    g_selection_hotkey_registered = false;
    g_capture_hotkey_registered = false;

    if (g_shortcut_recording) {
        return;
    }

    if (g_selection_keycode >= 0) {
        EventHotKeyID selId = { 'LTRN', 1 };
        OSStatus st = RegisterEventHotKey(
            (UInt32)g_selection_keycode,
            lt_to_carbon_mods(g_selection_mods),
            selId,
            GetApplicationEventTarget(),
            0,
            &g_selection_hotkey_ref
        );
        g_selection_hotkey_registered = (st == noErr);
    }
    if (g_capture_keycode >= 0) {
        EventHotKeyID capId = { 'LTRN', 2 };
        OSStatus st = RegisterEventHotKey(
            (UInt32)g_capture_keycode,
            lt_to_carbon_mods(g_capture_mods),
            capId,
            GetApplicationEventTarget(),
            0,
            &g_capture_hotkey_ref
        );
        g_capture_hotkey_registered = (st == noErr);
    }
}

// Returns true when event matched an app-handled global shortcut (so local monitor can suppress beep)
static bool lt_handle_ns_event(NSEvent *event) {
    if (!event) return false;
    CGEventRef cgEv = [event CGEvent];
    if (cgEv && CGEventGetIntegerValueField(cgEv, kCGEventSourceUserData) == kLTSyntheticEventMagic) {
        return false;
    }

    NSEventType type = [event type];
    if (g_shortcut_recording && (type == NSEventTypeFlagsChanged || type == NSEventTypeKeyDown)) {
        return false;
    }
    CGPoint pt = lt_current_topleft_pointer();

    if (type == NSEventTypeFlagsChanged) {
        NSEventModifierFlags flags = [event modifierFlags];
        unsigned short keyCode = [event keyCode];
        lt_sync_modifier_keycodes(keyCode, flags);

        bool cmdHeld = (flags & NSEventModifierFlagCommand) != 0;
        bool shiftHeld = (flags & NSEventModifierFlagShift) != 0;
        bool optHeld = (flags & NSEventModifierFlagOption) != 0;
        bool ctrlHeld = (flags & NSEventModifierFlagControl) != 0;
        bool anyModHeld = cmdHeld || shiftHeld || optHeld || ctrlHeld;

        // Detect a physical key-down of the configured trigger key itself.
        // Because macOS FlagsChanged never auto-repeats, receiving the trigger key's own keyCode
        // while its active flag is ON is strictly a fresh physical press (never a chord tail release
        // such as lifting Command before Option in Cmd+Opt+T, where keyCode is kVK_Command).
        bool isFreshTriggerKeyDown = false;
        switch (g_trigger_modifier) {
            case 1: // LeftOption
                isFreshTriggerKeyDown = (keyCode == kVK_Option) && optHeld && g_left_opt_down;
                break;
            case 2: // RightOption
                isFreshTriggerKeyDown = (keyCode == kVK_RightOption) && optHeld && g_right_opt_down;
                break;
            case 3: // Control
                isFreshTriggerKeyDown = ((keyCode == kVK_Control && ctrlHeld && g_left_ctrl_down) ||
                                         (keyCode == kVK_RightControl && ctrlHeld && g_right_ctrl_down));
                break;
            case 0: // AltOrOption
            default:
                isFreshTriggerKeyDown = ((keyCode == kVK_Option && optHeld && g_left_opt_down) ||
                                         (keyCode == kVK_RightOption && optHeld && g_right_opt_down));
                break;
        }

        // Ignore Command/Shift-chord shortcuts so Cmd+Tab / Cmd+Opt+T never false-trigger hover
        // on release when Command is lifted before Option!
        if (cmdHeld || shiftHeld) {
            g_other_key_during_tap = true;
            g_chord_poisoned = true;
        }
        // Clear stale chord poison when all modifiers are up OR when the user freshly presses the
        // standalone trigger key with no Command/Shift held (recovers immediately if Dock / Spotlight /
        // Secure Input swallowed a prior shortcut's modifier key-up event).
        if (!anyModHeld || (isFreshTriggerKeyDown && !cmdHeld && !shiftHeld)) {
            g_chord_poisoned = false;
        }

        bool nowTrigger = !cmdHeld && !shiftHeld && !g_chord_poisoned && lt_is_trigger_active(flags);
        bool nowSentence = lt_is_sentence_mod_active(flags);

        if (nowTrigger && (!g_trigger_down || isFreshTriggerKeyDown)) {
            g_trigger_down = true;
            g_sentence_mod_down = nowSentence;
            g_other_key_during_tap = nowSentence || cmdHeld || shiftHeld;
            g_tap_press_time = CFAbsoluteTimeGetCurrent();
            g_tap_press_point = pt;

            lt_emit_event(@{
                @"kind": @"triggerPressed",
                @"sentenceModifier": nowSentence ? @YES : @NO,
                @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
            });
        } else if (!nowTrigger && g_trigger_down) {
            g_trigger_down = false;
            g_sentence_mod_down = false;
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            double tapDuration = now - g_tap_press_time;
            double moveDist = hypot(pt.x - g_tap_press_point.x, pt.y - g_tap_press_point.y);
            bool cleanTap = (!g_other_key_during_tap && !g_chord_poisoned && !cmdHeld && !shiftHeld && tapDuration < 0.45 && moveDist < 20.0);

            bool fireDoubleTap = false;
            if (g_double_tap_enabled && cleanTap) {
                if (now - g_last_tap_release_time <= 0.38) {
                    g_last_tap_release_time = 0.0;
                    fireDoubleTap = true;
                } else {
                    g_last_tap_release_time = now;
                }
            } else {
                g_last_tap_release_time = 0.0;
            }

            bool emitCleanTap = cleanTap && !fireDoubleTap;
            lt_emit_event(@{
                @"kind": @"triggerReleased",
                @"cleanTap": emitCleanTap ? @YES : @NO,
                @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
            });

            if (fireDoubleTap) {
                lt_emit_event(@{
                    @"kind": @"doubleTapSelection",
                    @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
                });
            }
        } else if (g_trigger_down && nowSentence != g_sentence_mod_down) {
            g_sentence_mod_down = nowSentence;
            g_other_key_during_tap = true;
            lt_emit_event(@{
                @"kind": @"sentenceModifierChanged",
                @"active": nowSentence ? @YES : @NO,
                @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
            });
        }
        return false;
    }

    if (type == NSEventTypeKeyDown) {
        unsigned short keyCode = [event keyCode];
        if (keyCode == kVK_ANSI_C && CFAbsoluteTimeGetCurrent() < g_ignore_synthetic_c_until) {
            return false;
        }
        NSEventModifierFlags flags = [event modifierFlags];
        uint32_t activeMods = lt_active_mod_mask(flags);
        bool isSelMatch = (g_selection_keycode >= 0 && (int32_t)keyCode == g_selection_keycode && activeMods == g_selection_mods);
        bool isCapMatch = (g_capture_keycode >= 0 && (int32_t)keyCode == g_capture_keycode && activeMods == g_capture_mods);

        g_other_key_during_tap = true;
        if (activeMods != 0) {
            g_chord_poisoned = true;
        }

        if ([event isARepeat]) {
            return (keyCode == kVK_Escape || isSelMatch || isCapMatch);
        }

        if (keyCode == kVK_Escape) {
            lt_emit_event(@{ @"kind": @"escapePressed" });
            return false;
        }

        // Fallback if Carbon RegisterEventHotKey could not claim the global shortcut
        if (isSelMatch) {
            if (!g_selection_hotkey_registered) {
                lt_emit_event(@{
                    @"kind": @"shortcutSelection",
                    @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
                });
            }
            return true;
        }

        if (isCapMatch) {
            if (!g_capture_hotkey_registered) {
                lt_emit_event(@{ @"kind": @"shortcutCapture" });
            }
            return true;
        }

        lt_emit_event(@{ @"kind": @"otherKeyPressed" });
        return false;
    }

    if (type == NSEventTypeMouseMoved || type == NSEventTypeLeftMouseDragged || type == NSEventTypeRightMouseDragged ||
        type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown) {
        // Self-heal stale modifier/chord state if macOS swallowed a modifier key-up during Cmd+Tab / Secure Input
        NSEventModifierFlags mFlags = [event modifierFlags];
        if ((mFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift)) == 0) {
            g_left_opt_down = false;
            g_right_opt_down = false;
            g_left_ctrl_down = false;
            g_right_ctrl_down = false;
            g_chord_poisoned = false;
            if (g_trigger_down) {
                g_trigger_down = false;
                g_sentence_mod_down = false;
                lt_emit_event(@{
                    @"kind": @"triggerReleased",
                    @"cleanTap": @NO,
                    @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
                });
            }
        }
    }

    if (type == NSEventTypeMouseMoved || type == NSEventTypeLeftMouseDragged || type == NSEventTypeRightMouseDragged) {
        lt_emit_event(@{
            @"kind": @"pointerMoved",
            @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
        });
        return false;
    }

    if (type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown || type == NSEventTypeOtherMouseDown) {
        g_other_key_during_tap = true;
        lt_emit_event(@{
            @"kind": @"globalMouseDown",
            @"pointer": @{ @"x": @(pt.x), @"y": @(pt.y) }
        });
    }
    return false;
}

void lt_macos_start_input_monitor(lt_input_event_cb callback) {
    g_input_cb = callback;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_activity_token) {
            // Prevent macOS App Nap from throttling global modifier RunLoop events or coalescing the
            // 25ms dwell timer when all windows are closed to the menu bar (LSUIElement background mode).
            g_activity_token = [[NSProcessInfo processInfo]
                beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep
                                  reason:@"Light Translate global modifier trigger monitor"];
        }
        NSEventMask keyMask = NSEventMaskFlagsChanged | NSEventMaskKeyDown;
        NSEventMask mouseMask = NSEventMaskMouseMoved
                              | NSEventMaskLeftMouseDragged
                              | NSEventMaskRightMouseDragged
                              | NSEventMaskLeftMouseDown
                              | NSEventMaskRightMouseDown
                              | NSEventMaskOtherMouseDown;

        if (g_global_key_monitor) [NSEvent removeMonitor:g_global_key_monitor];
        if (g_global_mouse_monitor) [NSEvent removeMonitor:g_global_mouse_monitor];
        if (g_local_event_monitor) [NSEvent removeMonitor:g_local_event_monitor];

        g_global_key_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:keyMask handler:^(NSEvent *event) {
            lt_handle_ns_event(event);
        }];

        g_global_mouse_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mouseMask handler:^(NSEvent *event) {
            lt_handle_ns_event(event);
        }];

        g_local_event_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:(keyMask | mouseMask) handler:^NSEvent *(NSEvent *event) {
            bool consumedShortcut = lt_handle_ns_event(event);
            return consumedShortcut ? nil : event;
        }];

        lt_sync_carbon_hotkeys_on_main();
    });
}

void lt_macos_update_trigger_config(
    int32_t modifier_kind,
    bool double_tap_selection,
    uint32_t selection_mods,
    const char *selection_key,
    uint32_t capture_mods,
    const char *capture_key
) {
    g_trigger_modifier = modifier_kind;
    g_double_tap_enabled = double_tap_selection;
    g_selection_mods = selection_mods;
    g_selection_keycode = lt_keycode_for_name(selection_key);
    g_capture_mods = capture_mods;
    g_capture_keycode = lt_keycode_for_name(capture_key);
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_sync_carbon_hotkeys_on_main();
    });
}

void lt_macos_set_shortcut_recording(bool active) {
    g_shortcut_recording = active;
    if (active) {
        g_trigger_down = false;
        g_sentence_mod_down = false;
        g_chord_poisoned = false;
        g_last_tap_release_time = 0.0;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_sync_carbon_hotkeys_on_main();
    });
}

// ============================================================================
// Permissions & Clipboard
// ============================================================================

bool lt_macos_check_accessibility(bool prompt) {
    if (prompt) {
        NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
        return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    }
    return AXIsProcessTrusted();
}

bool lt_macos_check_screen_recording(void) {
    return CGPreflightScreenCaptureAccess();
}

bool lt_macos_request_screen_recording(void) {
    return CGRequestScreenCaptureAccess();
}

bool lt_macos_write_clipboard(const char *text_utf8) {
    if (!text_utf8) return false;
    NSString *str = [NSString stringWithUTF8String:text_utf8];
    if (!str) return false;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb setString:str forType:NSPasteboardTypeString];
}

// ============================================================================
// Window Discovery (Relaxed Layer Rules: Supports Popovers/Menus/Floating Panels)
// ============================================================================

typedef struct {
    pid_t pid;
    uint32_t window_id;
    CGRect bounds;
    bool valid;
} LTWindowHit;

static LTWindowHit lt_topmost_window_at(CGPoint pt) {
    LTWindowHit res = {0, 0, CGRectZero, false};
    pid_t selfPid = getpid();
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID
    );
    if (!list) return res;

    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(list, i);
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        pid_t ownerPid = [info[(id)kCGWindowOwnerPID] intValue];
        uint32_t winNum = [info[(id)kCGWindowNumber] unsignedIntValue];
        int layer = [info[(id)kCGWindowLayer] intValue];
        double alpha = info[(id)kCGWindowAlpha] ? [info[(id)kCGWindowAlpha] doubleValue] : 1.0;

        if (ownerPid <= 0 || ownerPid == selfPid || alpha <= 0.01) continue;
        // Strictly match normal app windows (0), floating/modal app panels (3, 8), and popup context menus (101).
        // Never match system HUD/overlay layers such as Screenshot (`screencaptureui` at layer 24) or Control Center (25)!
        if (!(layer == 0 || layer == 3 || layer == 8 || layer == NSPopUpMenuWindowLevel)) {
            continue;
        }

        NSDictionary *boundsDict = info[(id)kCGWindowBounds];
        CGRect rect = CGRectZero;
        if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &rect)) {
            continue;
        }
        if (rect.size.width < 4 || rect.size.height < 4) continue;

        if (CGRectContainsPoint(rect, pt)) {
            NSString *ownerName = info[(id)kCGWindowOwnerName] ?: @"";
            if ([ownerName isEqualToString:@"Window Server"] ||
                [ownerName isEqualToString:@"loginwindow"] ||
                [ownerName isEqualToString:@"ScreenSaverEngine"] ||
                [ownerName isEqualToString:@"Screenshot"] ||
                [ownerName isEqualToString:@"screencaptureui"] ||
                [ownerName isEqualToString:@"Control Center"] ||
                [ownerName isEqualToString:@"Dock"] ||
                [ownerName isEqualToString:@"WindowManager"] ||
                [ownerName isEqualToString:@"SystemUIServer"] ||
                [ownerName isEqualToString:@"Notification Center"]) {
                continue;
            }
            res.pid = ownerPid;
            res.window_id = winNum;
            res.bounds = rect;
            res.valid = true;
            break;
        }
    }
    CFRelease(list);
    return res;
}

static NSString *lt_bundle_id_for_pid(pid_t pid) {
    if (pid <= 0) return nil;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    return app.bundleIdentifier ?: app.localizedName;
}

char *lt_macos_app_id_at_point(double x, double y) {
    LTWindowHit hit = lt_topmost_window_at(CGPointMake(x, y));
    if (!hit.valid) return NULL;
    return lt_strdup_ns(lt_bundle_id_for_pid(hit.pid));
}

char *lt_macos_focused_app_id(void) {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (!front || front.processIdentifier == getpid()) return NULL;
    return lt_strdup_ns(front.bundleIdentifier ?: front.localizedName);
}

// ============================================================================
// Accessibility Helpers + Auto-Wake Chromium/Electron + Subtree & Paragraph Traversal
// ============================================================================

static NSMutableSet<NSNumber *> *lt_awakened_pids(void) {
    static NSMutableSet<NSNumber *> *set = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

static bool lt_is_chromium_or_electron_bundle(NSString *bundleId) {
    NSString *lower = (bundleId ?: @"").lowercaseString;
    return ([lower containsString:@"chrome"] ||
            [lower containsString:@"chromium"] ||
            [lower containsString:@"brave"] ||
            [lower containsString:@"edgemac"] ||
            [lower containsString:@"arc"] ||
            [lower containsString:@"vivaldi"] ||
            [lower containsString:@"firefox"] ||
            [lower containsString:@"zen"] ||
            [lower containsString:@"safari"] ||
            [lower containsString:@"webkit"] ||
            [lower containsString:@"vscode"] ||
            [lower containsString:@"electron"] ||
            [lower containsString:@"notion"] ||
            [lower containsString:@"obsidian"] ||
            [lower containsString:@"cursor"] ||
            [lower containsString:@"antigravity"] ||
            [lower containsString:@"slack"] ||
            [lower containsString:@"discord"] ||
            [lower containsString:@"feishu"] ||
            [lower containsString:@"lark"] ||
            [lower containsString:@"ego"] ||
            [lower containsString:@"grok"]);
}

static bool lt_ensure_app_ax_awake(pid_t pid, NSString *bundleId, bool forceEnhanced) {
    if (pid <= 0) return false;
    bool firstWake = false;
    NSMutableSet<NSNumber *> *awakened = lt_awakened_pids();
    @synchronized (awakened) {
        if (![awakened containsObject:@(pid)]) {
            [awakened addObject:@(pid)];
            firstWake = true;
        }
    }

    bool isLazyWebApp = lt_is_chromium_or_electron_bundle(bundleId);
    if (!firstWake && !isLazyWebApp && !forceEnhanced) {
        return false;
    }

    AXUIElementRef appElem = AXUIElementCreateApplication(pid);
    if (!appElem) return firstWake;
    AXUIElementSetMessagingTimeout(appElem, 0.2f);

    // Re-assert AXManualAccessibility = true so Chromium / Electron / Firefox renderers that auto-disabled
    // accessibility after idle or spawned new tab processes immediately rebuild their DOM AX trees.
    AXUIElementSetAttributeValue(appElem, CFSTR("AXManualAccessibility"), kCFBooleanTrue);

    if ((firstWake || forceEnhanced) && isLazyWebApp) {
        AXUIElementSetAttributeValue(appElem, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    }
    CFRelease(appElem);
    return firstWake;
}

static NSString *lt_ax_string(AXUIElementRef elem, CFStringRef attr) {
    if (!elem) return nil;
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(elem, attr, &val) != kAXErrorSuccess || !val) {
        return nil;
    }
    NSString *res = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)val copy];
    } else if (CFGetTypeID(val) == CFAttributedStringGetTypeID()) {
        res = [[(__bridge NSAttributedString *)val string] copy];
    }
    CFRelease(val);
    return res;
}

static bool lt_ax_is_protected(AXUIElementRef elem) {
    NSString *role = lt_ax_string(elem, kAXRoleAttribute);
    NSString *subrole = lt_ax_string(elem, kAXSubroleAttribute);
    if ([subrole isEqualToString:@"AXSecureTextField"]) return true;
    if (role && [role hasSuffix:@"SecureTextField"]) return true;
    return false;
}

static bool lt_ax_frame(AXUIElementRef elem, CGRect *outRect) {
    if (!elem) return false;
    CFTypeRef posVal = NULL;
    CFTypeRef sizeVal = NULL;
    bool ok = false;
    if (AXUIElementCopyAttributeValue(elem, kAXPositionAttribute, &posVal) == kAXErrorSuccess &&
        AXUIElementCopyAttributeValue(elem, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess &&
        posVal && sizeVal &&
        CFGetTypeID(posVal) == AXValueGetTypeID() &&
        CFGetTypeID(sizeVal) == AXValueGetTypeID()) {
        CGPoint origin = CGPointZero;
        CGSize size = CGSizeZero;
        if (AXValueGetValue((AXValueRef)posVal, kAXValueCGPointType, &origin) &&
            AXValueGetValue((AXValueRef)sizeVal, kAXValueCGSizeType, &size) &&
            size.width > 0 && size.height > 0 && isfinite(origin.x) && isfinite(origin.y)) {
            *outRect = CGRectMake(origin.x, origin.y, size.width, size.height);
            ok = true;
        }
    }
    if (posVal) CFRelease(posVal);
    if (sizeVal) CFRelease(sizeVal);
    return ok;
}

static NSString *lt_ax_string_for_range(AXUIElementRef elem, CFRange range) {
    AXValueRef param = AXValueCreate(kAXValueCFRangeType, &range);
    if (!param) return nil;
    CFTypeRef val = NULL;
    NSString *res = nil;
    if (AXUIElementCopyParameterizedAttributeValue(elem, kAXStringForRangeParameterizedAttribute, param, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) {
            res = [(__bridge NSString *)val copy];
        } else if (CFGetTypeID(val) == CFAttributedStringGetTypeID()) {
            res = [[(__bridge NSAttributedString *)val string] copy];
        }
        CFRelease(val);
    }
    CFRelease(param);
    return res;
}

static bool lt_ax_bounds_for_range(AXUIElementRef elem, CFRange range, CGRect *outRect) {
    AXValueRef param = AXValueCreate(kAXValueCFRangeType, &range);
    if (!param) return false;
    CFTypeRef val = NULL;
    bool ok = false;
    if (AXUIElementCopyParameterizedAttributeValue(elem, kAXBoundsForRangeParameterizedAttribute, param, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == AXValueGetTypeID()) {
            CGRect r = CGRectZero;
            if (AXValueGetValue((AXValueRef)val, kAXValueCGRectType, &r) && r.size.width > 0 && r.size.height > 0) {
                *outRect = r;
                ok = true;
            }
        }
        CFRelease(val);
    }
    CFRelease(param);
    return ok;
}

static bool lt_ax_raw_range_for_position(AXUIElementRef elem, CGPoint pt, CFRange *outRange) {
    AXValueRef param = AXValueCreate(kAXValueCGPointType, &pt);
    if (!param) return false;
    CFTypeRef val = NULL;
    bool ok = false;
    if (AXUIElementCopyParameterizedAttributeValue(elem, kAXRangeForPositionParameterizedAttribute, param, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == AXValueGetTypeID()) {
            CFRange r = CFRangeMake(0, 0);
            if (AXValueGetValue((AXValueRef)val, kAXValueCFRangeType, &r) && r.location >= 0 && r.length >= 0) {
                *outRange = r;
                ok = true;
            }
        }
        CFRelease(val);
    }
    CFRelease(param);
    return ok;
}

static bool lt_ax_range_for_position(AXUIElementRef elem, CGPoint pt, CFRange *outRange) {
    CFRange r = CFRangeMake(0, 0);
    if (lt_ax_raw_range_for_position(elem, pt, &r) && r.length > 0) {
        *outRange = r;
        return true;
    }
    return false;
}

static bool lt_ax_has_verified_range_at_point(
    AXUIElementRef elem,
    CGPoint pt,
    CFRange *outRange,
    CGRect *outCharBounds,
    bool *outHasCharBounds
) {
    CFRange r = CFRangeMake(0, 0);
    if (!lt_ax_raw_range_for_position(elem, pt, &r) || r.length > 128) {
        return false;
    }

    // Zero-length CFRange(loc, 0) can mean either an unmapped heading (e.g. Chrome `chrome://flags`
    // returning {0, 0}) OR a genuine inter-glyph caret hit in NSTextView / WebKit / Gecko / Xcode.
    // Accept zero-length hits ONLY when probing the adjacent 1-char glyph produces an exact verified
    // bounding box right under `pt`!
    if (r.length == 0) {
        CGRect b = CGRectZero;
        CFRange probe = CFRangeMake(r.location, 1);
        if (lt_ax_bounds_for_range(elem, probe, &b) && CGRectContainsPoint(CGRectInset(b, -14.0, -10.0), pt)) {
            if (outRange) *outRange = probe;
            if (outCharBounds) *outCharBounds = b;
            if (outHasCharBounds) *outHasCharBounds = true;
            return true;
        }
        if (r.location > 0) {
            CFRange prevProbe = CFRangeMake(r.location - 1, 1);
            if (lt_ax_bounds_for_range(elem, prevProbe, &b) && CGRectContainsPoint(CGRectInset(b, -14.0, -10.0), pt)) {
                if (outRange) *outRange = prevProbe;
                if (outCharBounds) *outCharBounds = b;
                if (outHasCharBounds) *outHasCharBounds = true;
                return true;
            }
        }
        return false;
    }

    CGRect b = CGRectZero;
    if (lt_ax_bounds_for_range(elem, r, &b)) {
        // Reject clamped / bogus character hits far away from the actual cursor position.
        if (!CGRectContainsPoint(CGRectInset(b, -24.0, -18.0), pt)) {
            return false;
        }
        if (outRange) *outRange = r;
        if (outCharBounds) *outCharBounds = b;
        if (outHasCharBounds) *outHasCharBounds = true;
        return true;
    }

    CGRect frame = CGRectZero;
    if (lt_ax_frame(elem, &frame)) {
        if (!CGRectContainsPoint(CGRectInset(frame, -8.0, -8.0), pt)) {
            return false;
        }
        // Without BoundsForRange, guard against controls that clamp unmapped points to index 0.
        if (r.location == 0 && frame.size.width > 80.0 && (pt.x - frame.origin.x) > 48.0) {
            return false;
        }
    }

    if (outRange) *outRange = r;
    if (outCharBounds) *outCharBounds = CGRectZero;
    if (outHasCharBounds) *outHasCharBounds = false;
    return true;
}

static bool lt_is_word_unichar(unichar ch) {
    if (ch < 128) {
        return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9');
    }
    return [[NSCharacterSet alphanumericCharacterSet] characterIsMember:ch];
}

static bool lt_is_word_joiner_unichar(unichar ch) {
    return ch == '\'' || ch == 0x2019 || ch == 0x2018 || ch == '-' || ch == 0x2010 || ch == 0x2011;
}

static bool lt_utf16_word_range_at(NSString *text, NSInteger hitOffset, NSInteger hitLen, CFRange *outWordRange) {
    NSInteger len = (NSInteger)text.length;
    if (!text || len <= 0 || hitOffset < 0 || hitOffset >= len) return false;

    NSInteger anchor = -1;
    if (lt_is_word_unichar([text characterAtIndex:(NSUInteger)hitOffset])) {
        anchor = hitOffset;
    }
    if (anchor < 0 && hitLen > 1) {
        NSInteger scanEnd = MIN(len, hitOffset + hitLen);
        for (NSInteger i = hitOffset; i < scanEnd; i++) {
            if (lt_is_word_unichar([text characterAtIndex:(NSUInteger)i])) {
                anchor = i;
                break;
            }
        }
    }
    if (anchor < 0) {
        if (hitOffset > 0 && lt_is_word_unichar([text characterAtIndex:(NSUInteger)(hitOffset - 1)])) {
            anchor = hitOffset - 1;
        } else if (hitOffset + 1 < len && lt_is_word_unichar([text characterAtIndex:(NSUInteger)(hitOffset + 1)])) {
            anchor = hitOffset + 1;
        }
    }
    if (anchor < 0) return false;

    NSInteger start = anchor;
    while (start > 0 && lt_is_word_unichar([text characterAtIndex:(NSUInteger)(start - 1)])) {
        start--;
    }
    NSInteger end = anchor + 1;
    while (end < len && lt_is_word_unichar([text characterAtIndex:(NSUInteger)end])) {
        end++;
    }
    while (end + 1 < len &&
           lt_is_word_joiner_unichar([text characterAtIndex:(NSUInteger)end]) &&
           lt_is_word_unichar([text characterAtIndex:(NSUInteger)(end + 1)])) {
        end++;
        while (end < len && lt_is_word_unichar([text characterAtIndex:(NSUInteger)end])) {
            end++;
        }
    }
    while (start >= 2 &&
           lt_is_word_joiner_unichar([text characterAtIndex:(NSUInteger)(start - 1)]) &&
           lt_is_word_unichar([text characterAtIndex:(NSUInteger)(start - 2)])) {
        start--;
        while (start > 0 && lt_is_word_unichar([text characterAtIndex:(NSUInteger)(start - 1)])) {
            start--;
        }
    }

    if (outWordRange) *outWordRange = CFRangeMake(start, end - start);
    return end > start;
}

static CFIndex lt_ax_char_count(AXUIElementRef elem) {
    CFTypeRef val = NULL;
    CFIndex count = -1;
    if (AXUIElementCopyAttributeValue(elem, kAXNumberOfCharactersAttribute, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)val, kCFNumberCFIndexType, &count);
        }
        CFRelease(val);
    }
    return count;
}

// ============================================================================
// Selection Extraction (AX Focused Element + Optional Safe Clipboard Fallback)
// ============================================================================

static NSString *lt_clipboard_fallback_copy(void) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger initialChange = [pb changeCount];

    // 1. Snapshot all existing pasteboard items & types
    NSMutableArray<NSDictionary<NSPasteboardType, NSData *> *> *backup = [NSMutableArray array];
    for (NSPasteboardItem *item in ([pb pasteboardItems] ?: @[])) {
        NSMutableDictionary<NSPasteboardType, NSData *> *entry = [NSMutableDictionary dictionary];
        for (NSPasteboardType t in [item types]) {
            NSData *d = [item dataForType:t];
            if (d) entry[t] = [d copy];
        }
        if (entry.count > 0) [backup addObject:entry];
    }

    // 2. Synthesize isolated Cmd+C via private event source, tagged so our global NSEvent monitor
    //    never mistakes the async delivery of synthetic Cmd+C for a user chord!
    g_ignore_synthetic_c_until = CFAbsoluteTimeGetCurrent() + 0.35;
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    CGEventRef keyDown = CGEventCreateKeyboardEvent(src, (CGKeyCode)kVK_ANSI_C, true);
    CGEventRef keyUp = CGEventCreateKeyboardEvent(src, (CGKeyCode)kVK_ANSI_C, false);
    if (keyDown) {
        CGEventSetFlags(keyDown, kCGEventFlagMaskCommand);
        CGEventSetIntegerValueField(keyDown, kCGEventSourceUserData, kLTSyntheticEventMagic);
        CGEventPost(kCGHIDEventTap, keyDown);
        CFRelease(keyDown);
    }
    if (keyUp) {
        CGEventSetFlags(keyUp, kCGEventFlagMaskCommand);
        CGEventSetIntegerValueField(keyUp, kCGEventSourceUserData, kLTSyntheticEventMagic);
        CGEventPost(kCGHIDEventTap, keyUp);
        CFRelease(keyUp);
    }
    if (src) CFRelease(src);

    // 3. Poll up to ~160ms for pasteboard update (breaks immediately once changeCount increments;
    //    accommodates Chromium/Electron Mojo IPC + web JS `copy` handlers without clobbering late copies)
    NSString *copied = nil;
    for (int i = 0; i < 32; i++) {
        usleep(5000); // 5ms
        if ([pb changeCount] != initialChange) {
            copied = [[pb stringForType:NSPasteboardTypeString] copy];
            break;
        }
    }
    g_ignore_synthetic_c_until = CFAbsoluteTimeGetCurrent() + 0.12;

    // 4. Restore original clipboard immediately
    [pb clearContents];
    if (backup.count > 0) {
        NSMutableArray<NSPasteboardItem *> *restored = [NSMutableArray arrayWithCapacity:backup.count];
        for (NSDictionary<NSPasteboardType, NSData *> *entry in backup) {
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            for (NSPasteboardType t in entry) {
                [item setData:entry[t] forType:t];
            }
            [restored addObject:item];
        }
        [pb writeObjects:restored];
    }

    return copied;
}

static NSString *lt_ax_string_for_marker_range(AXUIElementRef elem, CFTypeRef markerRange) {
    if (!elem || !markerRange) return nil;
    CFTypeRef val = NULL;
    NSString *res = nil;
    if (AXUIElementCopyParameterizedAttributeValue(elem, CFSTR("AXStringForTextMarkerRange"), markerRange, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) {
            res = [(__bridge NSString *)val copy];
        } else if (CFGetTypeID(val) == CFAttributedStringGetTypeID()) {
            res = [[(__bridge NSAttributedString *)val string] copy];
        }
        CFRelease(val);
    }
    if (!res || res.length == 0) {
        CFTypeRef attrVal = NULL;
        if (AXUIElementCopyParameterizedAttributeValue(elem, CFSTR("AXAttributedStringForTextMarkerRange"), markerRange, &attrVal) == kAXErrorSuccess && attrVal) {
            if (CFGetTypeID(attrVal) == CFAttributedStringGetTypeID()) {
                res = [[(__bridge NSAttributedString *)attrVal string] copy];
            } else if (CFGetTypeID(attrVal) == CFStringGetTypeID()) {
                res = [(__bridge NSString *)attrVal copy];
            }
            CFRelease(attrVal);
        }
    }
    return res;
}

static bool lt_ax_bounds_for_marker_range(AXUIElementRef elem, CFTypeRef markerRange, CGRect *outRect) {
    if (!elem || !markerRange) return false;
    CFTypeRef boundsVal = NULL;
    bool ok = false;
    if (AXUIElementCopyParameterizedAttributeValue(elem, CFSTR("AXBoundsForTextMarkerRange"), markerRange, &boundsVal) == kAXErrorSuccess && boundsVal) {
        if (CFGetTypeID(boundsVal) == AXValueGetTypeID()) {
            CGRect r = CGRectZero;
            if (AXValueGetValue((AXValueRef)boundsVal, kAXValueCGRectType, &r) && r.size.width > 0 && r.size.height > 0) {
                *outRect = r;
                ok = true;
            }
        }
        CFRelease(boundsVal);
    }
    return ok;
}

static bool lt_extract_selection_from_ax_element(
    AXUIElementRef elem,
    CGPoint pt,
    NSString *appId,
    NSDictionary **outResp,
    bool *outBlockedSensitive
) {
    if (!elem) return false;
    AXUIElementSetMessagingTimeout(elem, 0.2f);

    pid_t ownerPid = 0;
    if (AXUIElementGetPid(elem, &ownerPid) == kAXErrorSuccess && ownerPid == getpid()) {
        return false;
    }
    if (lt_ax_is_protected(elem)) {
        if (outBlockedSensitive) *outBlockedSensitive = true;
        return false;
    }

    NSString *role = lt_ax_string(elem, kAXRoleAttribute);
    CGRect elemRect = CGRectZero;
    bool hasElemRect = lt_ax_frame(elem, &elemRect);
    NSString *selText = lt_ax_string(elem, kAXSelectedTextAttribute);
    CGRect selBounds = CGRectZero;
    bool hasBounds = false;
    CFRange selectedRange = CFRangeMake(0, 0);
    bool hasSelectedRange = false;

    CFTypeRef rangeRef = NULL;
    if (AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute, &rangeRef) == kAXErrorSuccess && rangeRef) {
        if (CFGetTypeID(rangeRef) == AXValueGetTypeID()) {
            CFRange r = CFRangeMake(0, 0);
            if (AXValueGetValue((AXValueRef)rangeRef, kAXValueCFRangeType, &r) && r.location >= 0 && r.length > 0) {
                selectedRange = r;
                hasSelectedRange = true;
                if (!selText || selText.length == 0) {
                    selText = lt_ax_string_for_range(elem, r);
                }
                hasBounds = lt_ax_bounds_for_range(elem, r, &selBounds);
            }
        }
        CFRelease(rangeRef);
    }

    if (!selText || selText.length == 0 || !hasBounds) {
        CFTypeRef markerRange = NULL;
        if (AXUIElementCopyAttributeValue(elem, CFSTR("AXSelectedTextMarkerRange"), &markerRange) == kAXErrorSuccess && markerRange) {
            if (!selText || selText.length == 0) {
                selText = lt_ax_string_for_marker_range(elem, markerRange);
            }
            if (!hasBounds) {
                hasBounds = lt_ax_bounds_for_marker_range(elem, markerRange, &selBounds);
            }
            CFRelease(markerRange);
        }
    }

    if (!selText || selText.length == 0) {
        CFTypeRef markerRangesRef = NULL;
        if (AXUIElementCopyAttributeValue(elem, CFSTR("AXSelectedTextMarkerRanges"), &markerRangesRef) == kAXErrorSuccess && markerRangesRef) {
            if (CFGetTypeID(markerRangesRef) == CFArrayGetTypeID()) {
                CFArrayRef arr = (CFArrayRef)markerRangesRef;
                CFIndex cnt = MIN(CFArrayGetCount(arr), 8);
                NSMutableString *joined = [NSMutableString string];
                for (CFIndex i = 0; i < cnt; i++) {
                    CFTypeRef mr = CFArrayGetValueAtIndex(arr, i);
                    NSString *piece = lt_ax_string_for_marker_range(elem, mr);
                    if (piece.length > 0) {
                        if (joined.length > 0) [joined appendString:@"\n"];
                        [joined appendString:piece];
                    }
                    CGRect pieceRect = CGRectZero;
                    if (lt_ax_bounds_for_marker_range(elem, mr, &pieceRect)) {
                        selBounds = hasBounds ? CGRectUnion(selBounds, pieceRect) : pieceRect;
                        hasBounds = true;
                    }
                }
                if (joined.length > 0) {
                    selText = joined;
                }
            }
            CFRelease(markerRangesRef);
        }
    }

    NSString *trimmed = [selText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed || trimmed.length == 0) {
        return false;
    }

    bool pointerInside = false;
    if (hasBounds && CGRectContainsPoint(CGRectInset(selBounds, -6.0, -6.0), pt)) {
        pointerInside = true;
        CFRange ptRange = CFRangeMake(0, 0);
        if (hasSelectedRange && lt_ax_range_for_position(elem, pt, &ptRange)) {
            if (ptRange.location < selectedRange.location ||
                ptRange.location >= selectedRange.location + selectedRange.length) {
                pointerInside = false;
            }
        }
    }

    NSMutableDictionary *resp = [@{
        @"status": @"ok",
        @"text": trimmed,
        @"source": @"accessibility",
        @"role": role ?: [NSNull null],
        @"pointerInside": pointerInside ? @YES : @NO,
        @"appId": appId ?: [NSNull null]
    } mutableCopy];
    if (hasBounds) {
        resp[@"rect"] = @{
            @"x": @(selBounds.origin.x),
            @"y": @(selBounds.origin.y),
            @"width": @(selBounds.size.width),
            @"height": @(selBounds.size.height)
        };
    }
    if (hasElemRect) {
        resp[@"elemRect"] = @{
            @"x": @(elemRect.origin.x),
            @"y": @(elemRect.origin.y),
            @"width": @(elemRect.size.width),
            @"height": @(elemRect.size.height)
        };
    }
    if (outResp) *outResp = resp;
    return true;
}

static bool lt_climb_ancestors_for_selection(
    AXUIElementRef startElem,
    int maxHops,
    CGPoint pt,
    NSString *appId,
    NSDictionary **outResp,
    bool *outBlockedSensitive
) {
    if (!startElem) return false;
    AXUIElementRef cur = (AXUIElementRef)CFRetain(startElem);
    for (int hop = 0; hop < maxHops; hop++) {
        CFTypeRef parentRef = NULL;
        AXError err = AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &parentRef);
        CFRelease(cur);
        if (err != kAXErrorSuccess || !parentRef || CFGetTypeID(parentRef) != AXUIElementGetTypeID()) {
            if (parentRef) CFRelease(parentRef);
            break;
        }
        AXUIElementRef parent = (AXUIElementRef)parentRef;
        AXUIElementSetMessagingTimeout(parent, 0.2f);
        NSString *pRole = lt_ax_string(parent, kAXRoleAttribute) ?: @"";
        if ([pRole isEqualToString:@"AXApplication"] || [pRole isEqualToString:@"AXWindow"]) {
            CFRelease(parent);
            break;
        }
        if ([pRole isEqualToString:@"AXWebArea"] ||
            [pRole isEqualToString:@"AXTextArea"] ||
            [pRole isEqualToString:@"AXDocument"] ||
            [pRole isEqualToString:@"AXScrollArea"]) {
            if (lt_extract_selection_from_ax_element(parent, pt, appId, outResp, outBlockedSensitive)) {
                CFRelease(parent);
                return true;
            }
            if (outBlockedSensitive && *outBlockedSensitive) {
                CFRelease(parent);
                return false;
            }
        }
        cur = parent;
    }
    return false;
}

static bool lt_probe_ax_selection_once(
    pid_t frontPid,
    CGPoint pt,
    NSString *appId,
    NSDictionary **outResp,
    bool *outBlockedSensitive,
    bool *outBareShell
) {
    if (outBlockedSensitive) *outBlockedSensitive = false;
    if (outBareShell) *outBareShell = false;

    AXUIElementRef sys = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(sys, 0.2f);
    CFTypeRef focusedRef = NULL;
    AXError err = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute, &focusedRef);
    CFRelease(sys);

    AXUIElementRef focused = NULL;
    if (err == kAXErrorSuccess && focusedRef && CFGetTypeID(focusedRef) == AXUIElementGetTypeID()) {
        focused = (AXUIElementRef)focusedRef;
        pid_t ownerPid = 0;
        if (AXUIElementGetPid(focused, &ownerPid) == kAXErrorSuccess && ownerPid == getpid()) {
            CFRelease(focusedRef);
            return false;
        }
        NSString *fRole = lt_ax_string(focused, kAXRoleAttribute) ?: @"";
        if ([fRole isEqualToString:@"AXWindow"] || [fRole isEqualToString:@"AXApplication"]) {
            if (outBareShell) *outBareShell = true;
        }
        if (lt_extract_selection_from_ax_element(focused, pt, appId, outResp, outBlockedSensitive)) {
            CFRelease(focusedRef);
            return true;
        }
        if (outBlockedSensitive && *outBlockedSensitive) {
            CFRelease(focusedRef);
            return false;
        }
    } else if (focusedRef) {
        CFRelease(focusedRef);
        focusedRef = NULL;
    } else {
        if (outBareShell) *outBareShell = true;
    }

    // Fallback A: Query frontmost application's own kAXFocusedUIElementAttribute if system-wide missed it
    if (frontPid > 0 && frontPid != getpid()) {
        AXUIElementRef appElem = AXUIElementCreateApplication(frontPid);
        if (appElem) {
            AXUIElementSetMessagingTimeout(appElem, 0.2f);
            CFTypeRef appFocusedRef = NULL;
            if (AXUIElementCopyAttributeValue(appElem, kAXFocusedUIElementAttribute, &appFocusedRef) == kAXErrorSuccess &&
                appFocusedRef && CFGetTypeID(appFocusedRef) == AXUIElementGetTypeID()) {
                AXUIElementRef appFocused = (AXUIElementRef)appFocusedRef;
                if (!focused || !CFEqual(focused, appFocused)) {
                    if (lt_extract_selection_from_ax_element(appFocused, pt, appId, outResp, outBlockedSensitive)) {
                        CFRelease(appFocusedRef);
                        CFRelease(appElem);
                        if (focusedRef) CFRelease(focusedRef);
                        return true;
                    }
                    if (outBlockedSensitive && *outBlockedSensitive) {
                        CFRelease(appFocusedRef);
                        CFRelease(appElem);
                        if (focusedRef) CFRelease(focusedRef);
                        return false;
                    }
                    if (lt_climb_ancestors_for_selection(appFocused, 10, pt, appId, outResp, outBlockedSensitive)) {
                        CFRelease(appFocusedRef);
                        CFRelease(appElem);
                        if (focusedRef) CFRelease(focusedRef);
                        return true;
                    }
                }
                CFRelease(appFocusedRef);
            }
            CFRelease(appElem);
        }
    }

    // Fallback B: When DOM `document.activeElement` on a web page is a `<button>`, `<a>`, or empty `<input>`,
    // climb from `focused` to the enclosing `AXWebArea` where the actual highlighted text selection lives!
    if (focused) {
        bool found = lt_climb_ancestors_for_selection(focused, 10, pt, appId, outResp, outBlockedSensitive);
        CFRelease(focusedRef);
        focusedRef = NULL;
        focused = NULL;
        if (found || (outBlockedSensitive && *outBlockedSensitive)) {
            return found;
        }
    }

    // Fallback C: Probe the element under cursor `(x, y)` (and its enclosing `AXWebArea`) within `frontPid`
    if (frontPid > 0 && frontPid != getpid()) {
        AXUIElementRef sysHit = AXUIElementCreateSystemWide();
        AXUIElementSetMessagingTimeout(sysHit, 0.2f);
        AXUIElementRef hitElem = NULL;
        AXError hitErr = AXUIElementCopyElementAtPosition(sysHit, (float)pt.x, (float)pt.y, &hitElem);
        CFRelease(sysHit);

        if (hitErr == kAXErrorSuccess && hitElem) {
            pid_t hitPid = 0;
            if (AXUIElementGetPid(hitElem, &hitPid) == kAXErrorSuccess && hitPid == frontPid) {
                NSString *hRole = lt_ax_string(hitElem, kAXRoleAttribute) ?: @"";
                if ([hRole isEqualToString:@"AXWindow"] || [hRole isEqualToString:@"AXApplication"]) {
                    if (outBareShell) *outBareShell = true;
                }
                if (lt_extract_selection_from_ax_element(hitElem, pt, appId, outResp, outBlockedSensitive)) {
                    CFRelease(hitElem);
                    return true;
                }
                if (!(outBlockedSensitive && *outBlockedSensitive)) {
                    if (lt_climb_ancestors_for_selection(hitElem, 12, pt, appId, outResp, outBlockedSensitive)) {
                        CFRelease(hitElem);
                        return true;
                    }
                }
            }
            CFRelease(hitElem);
        }
    }

    return false;
}

char *lt_macos_extract_selection_json(double x, double y, bool allow_clipboard_fallback) {
    CGPoint pt = CGPointMake(x, y);
    if (!AXIsProcessTrusted()) {
        return lt_json_encode(@{ @"status": @"permissionDenied" });
    }

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    NSString *appId = front ? (front.bundleIdentifier ?: front.localizedName) : nil;
    pid_t frontPid = front ? front.processIdentifier : 0;
    bool justAwakened = false;
    if (frontPid > 0 && frontPid != getpid()) {
        justAwakened = lt_ensure_app_ax_awake(frontPid, appId, false);
    }

    NSDictionary *selResp = nil;
    bool blockedSensitive = false;
    bool bareShell = false;
    if (lt_probe_ax_selection_once(frontPid, pt, appId, &selResp, &blockedSensitive, &bareShell)) {
        return lt_json_encode(selResp);
    }
    if (blockedSensitive) {
        return lt_json_encode(@{ @"status": @"blockedSensitive" });
    }

    // If a lazy browser/Electron tab hasn't attached its AX tree yet (`bareShell` or `justAwakened`),
    // force-wake enhanced AX and retry once after 50ms so first-tap selection works immediately.
    if ((justAwakened || bareShell) && frontPid > 0 && frontPid != getpid() && lt_is_chromium_or_electron_bundle(appId)) {
        lt_ensure_app_ax_awake(frontPid, appId, true);
        usleep(50000);
        if (lt_probe_ax_selection_once(frontPid, pt, appId, &selResp, &blockedSensitive, NULL)) {
            return lt_json_encode(selResp);
        }
        if (blockedSensitive) {
            return lt_json_encode(@{ @"status": @"blockedSensitive" });
        }
    }

    // Optional safe clipboard backup-copy-restore fallback
    if (allow_clipboard_fallback && front && frontPid != getpid()) {
        NSString *copied = lt_clipboard_fallback_copy();
        NSString *trimmed = [copied stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed && trimmed.length > 0) {
            return lt_json_encode(@{
                @"status": @"ok",
                @"text": trimmed,
                @"source": @"clipboardFallback",
                @"appId": appId ?: [NSNull null]
            });
        }
    }

    return lt_json_encode(@{ @"status": @"none" });
}

// ============================================================================
// 4-Level, 24-Node Bounded Subtree Search + Cross-Node Paragraph Aggregation
// ============================================================================

static NSString *lt_best_element_text(AXUIElementRef elem, NSString *role) {
    NSString *val = lt_ax_string(elem, kAXValueAttribute);
    NSString *title = lt_ax_string(elem, kAXTitleAttribute);
    NSString *desc = lt_ax_string(elem, kAXDescriptionAttribute);
    if ([role isEqualToString:@"AXStaticText"] || [role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXTextField"]) {
        if (val.length > 0) return val;
        if (title.length > 0) return title;
    } else {
        if (title.length > 0) return title;
        if (val.length > 0) return val;
    }
    if (desc.length > 0 && desc.length <= 160) return desc;
    return nil;
}

// Bounded DFS (max depth 5, up to 160 fast sibling-frame checks per container, 40 overlapping nodes inspected)
static AXUIElementRef lt_find_deepest_text_child_retained(
    AXUIElementRef root,
    CGPoint pt,
    pid_t expectedPid,
    int depth,
    int *visitedBudget
) {
    if (!root || depth > 5 || *visitedBudget <= 0) return NULL;

    CFTypeRef childrenRef = NULL;
    if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &childrenRef) != kAXErrorSuccess || !childrenRef) {
        return NULL;
    }
    if (CFGetTypeID(childrenRef) != CFArrayGetTypeID()) {
        CFRelease(childrenRef);
        return NULL;
    }

    CFArrayRef children = (CFArrayRef)childrenRef;
    CFIndex count = MIN(CFArrayGetCount(children), 160);
    AXUIElementRef bestMatch = NULL;
    bool bestHasRange = false;
    CGFloat bestArea = CGFLOAT_MAX;

    for (CFIndex i = 0; i < count && *visitedBudget > 0; i++) {
        AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
        if (!child) continue;
        AXUIElementSetMessagingTimeout(child, 0.18f);

        // Filter by bounding rectangle FIRST so off-target siblings on long web pages never exhaust
        // `visitedBudget` before we reach the paragraph under `pt`!
        CGRect frame = CGRectZero;
        bool hasFrame = lt_ax_frame(child, &frame);
        if (hasFrame) {
            CGRect expanded = CGRectInset(frame, -4.0, -4.0);
            if (!CGRectContainsPoint(expanded, pt)) {
                continue;
            }
        }

        (*visitedBudget)--;

        pid_t childPid = 0;
        if (AXUIElementGetPid(child, &childPid) == kAXErrorSuccess && childPid != expectedPid) {
            continue;
        }
        if (lt_ax_is_protected(child)) {
            continue;
        }

        // Recurse deeper first to prefer exact inline leaf (`<span>`, `<a>`, `AXStaticText`)
        AXUIElementRef deeper = lt_find_deepest_text_child_retained(child, pt, expectedPid, depth + 1, visitedBudget);
        if (deeper) {
            bool candHasRange = lt_ax_has_verified_range_at_point(deeper, pt, NULL, NULL, NULL);
            CGRect candFrame = CGRectZero;
            CGFloat candArea = lt_ax_frame(deeper, &candFrame)
                ? (candFrame.size.width * candFrame.size.height)
                : (hasFrame ? frame.size.width * frame.size.height : CGFLOAT_MAX - 1.0);
            if ((candHasRange && !bestHasRange) || (candHasRange == bestHasRange && candArea < bestArea)) {
                if (bestMatch) CFRelease(bestMatch);
                bestMatch = deeper;
                bestHasRange = candHasRange;
                bestArea = candArea;
            } else {
                CFRelease(deeper);
            }
            continue;
        }

        bool childHasRange = lt_ax_has_verified_range_at_point(child, pt, NULL, NULL, NULL);
        NSString *role = lt_ax_string(child, kAXRoleAttribute) ?: @"";
        NSString *txt = lt_best_element_text(child, role);
        NSString *trimmed = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (childHasRange || (trimmed.length > 0 && hasFrame)) {
            CGFloat area = hasFrame ? (frame.size.width * frame.size.height) : (CGFLOAT_MAX - 1.0);
            if ((childHasRange && !bestHasRange) || (childHasRange == bestHasRange && area < bestArea)) {
                if (bestMatch) CFRelease(bestMatch);
                bestMatch = (AXUIElementRef)CFRetain(child);
                bestHasRange = childHasRange;
                bestArea = area;
            }
        }
    }

    CFRelease(childrenRef);
    return bestMatch;
}

// Collect inline text descendants of a paragraph container, tracking the UTF-16 start offset of `targetElem`
static void lt_collect_paragraph_inline_text(
    AXUIElementRef node,
    AXUIElementRef targetElem,
    NSMutableString *buffer,
    NSInteger *outTargetStart,
    int depth,
    int *budget
) {
    if (!node || depth > 4 || *budget <= 0 || buffer.length >= 2000) return;
    (*budget)--;

    bool isTarget = CFEqual(node, targetElem);
    NSString *role = lt_ax_string(node, kAXRoleAttribute) ?: @"";

    if ([role isEqualToString:@"AXStaticText"]) {
        NSString *val = lt_ax_string(node, kAXValueAttribute) ?: lt_ax_string(node, kAXTitleAttribute);
        if (val.length > 0) {
            if (buffer.length > 0) {
                unichar prev = [buffer characterAtIndex:buffer.length - 1];
                unichar first = [val characterAtIndex:0];
                bool prevSpace = [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:prev];
                bool nextPunct = [[NSCharacterSet characterSetWithCharactersInString:@".,!?;:)]}”’"] characterIsMember:first];
                if (!prevSpace && !nextPunct) {
                    [buffer appendString:@" "];
                }
            }
            if (isTarget && *outTargetStart < 0) {
                *outTargetStart = (NSInteger)buffer.length;
            }
            if (buffer.length + val.length <= 2000) {
                [buffer appendString:val];
            }
        }
        return;
    }

    if (isTarget && *outTargetStart < 0) {
        *outTargetStart = (NSInteger)buffer.length;
    }

    CFTypeRef childrenRef = NULL;
    if (AXUIElementCopyAttributeValue(node, kAXChildrenAttribute, &childrenRef) != kAXErrorSuccess || !childrenRef) {
        return;
    }
    if (CFGetTypeID(childrenRef) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)childrenRef;
        CFIndex count = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < count && *budget > 0 && buffer.length < 2000; i++) {
            AXUIElementRef child = (AXUIElementRef)CFArrayGetValueAtIndex(arr, i);
            lt_collect_paragraph_inline_text(child, targetElem, buffer, outTargetStart, depth + 1, budget);
        }
    }
    CFRelease(childrenRef);
}

// Climb 1~2 parent levels to assemble a full paragraph across fragmented DOM inline nodes (`<a>`, `<code>`, `<span>`)
static NSDictionary *lt_try_aggregate_parent_paragraph(AXUIElementRef leaf, NSInteger leafHitOffset) {
    AXUIElementRef current = (AXUIElementRef)CFRetain(leaf);
    NSDictionary *bestResult = nil;

    for (int climb = 0; climb < 2; climb++) {
        CFTypeRef parentRef = NULL;
        AXError err = AXUIElementCopyAttributeValue(current, kAXParentAttribute, &parentRef);
        CFRelease(current);
        if (err != kAXErrorSuccess || !parentRef || CFGetTypeID(parentRef) != AXUIElementGetTypeID()) {
            if (parentRef) CFRelease(parentRef);
            break;
        }
        AXUIElementRef parent = (AXUIElementRef)parentRef;
        AXUIElementSetMessagingTimeout(parent, 0.2f);
        NSString *pRole = lt_ax_string(parent, kAXRoleAttribute) ?: @"";

        // Stop before climbing into whole-window / scroll-area / web-root containers
        if ([pRole isEqualToString:@"AXWindow"] ||
            [pRole isEqualToString:@"AXScrollArea"] ||
            [pRole isEqualToString:@"AXWebArea"] ||
            [pRole isEqualToString:@"AXApplication"]) {
            CFRelease(parent);
            break;
        }

        CGRect pFrame = CGRectZero;
        if (lt_ax_frame(parent, &pFrame) && pFrame.size.height <= 420.0) {
            NSMutableString *buf = [NSMutableString string];
            NSInteger targetStart = -1;
            int budget = 36;
            lt_collect_paragraph_inline_text(parent, leaf, buf, &targetStart, 0, &budget);
            if (targetStart >= 0 && buf.length > 0) {
                bestResult = @{
                    @"paragraphText": [buf copy],
                    @"paragraphHitOffset": @(targetStart + leafHitOffset)
                };
                // If we already see sentence punctuation, 1~2 levels is enough
                if ([buf containsString:@"."] || [buf containsString:@"!"] || [buf containsString:@"?"] || [buf containsString:@"。"]) {
                    CFRelease(parent);
                    break;
                }
            }
        }
        current = parent; // transfers retain to next iteration
    }
    return bestResult;
}

static bool lt_is_bare_ax_container_role(NSString *role) {
    if (!role || role.length == 0) return true;
    return ([role isEqualToString:@"AXWindow"] ||
            [role isEqualToString:@"AXApplication"] ||
            [role isEqualToString:@"AXWebArea"] ||
            [role isEqualToString:@"AXScrollArea"] ||
            [role isEqualToString:@"AXSplitGroup"] ||
            [role isEqualToString:@"AXLayoutArea"] ||
            [role isEqualToString:@"AXGroup"]);
}

char *lt_macos_extract_hover_ax_json(double x, double y) {
    if (!AXIsProcessTrusted()) {
        return lt_json_encode(@{ @"status": @"permissionDenied" });
    }

    CGPoint pt = CGPointMake(x, y);
    LTWindowHit winHit = lt_topmost_window_at(pt);
    if (!winHit.valid) {
        return lt_json_encode(@{ @"status": @"positionUnresolved" });
    }

    NSString *appId = lt_bundle_id_for_pid(winHit.pid);
    bool justAwakened = lt_ensure_app_ax_awake(winHit.pid, appId, false);
    bool isLazyWebApp = lt_is_chromium_or_electron_bundle(appId);
    int maxAttempts = (justAwakened || isLazyWebApp) ? 3 : 2;

    AXUIElementRef hitElem = NULL;
    CFRange charRange = CFRangeMake(0, 0);
    CGRect charBounds = CGRectZero;
    bool hasCharBounds = false;
    bool hasRange = false;
    NSString *role = @"";
    CGRect elemRect = CGRectZero;
    bool hasElemRect = false;

    for (int attempt = 0; attempt < maxAttempts; attempt++) {
        if (attempt > 0) {
            if (hitElem) {
                CFRelease(hitElem);
                hitElem = NULL;
            }
            if (isLazyWebApp) {
                lt_ensure_app_ax_awake(winHit.pid, appId, true);
            }
            usleep(attempt == 1 ? 45000 : 60000);
        }

        AXUIElementRef sys = AXUIElementCreateSystemWide();
        AXUIElementSetMessagingTimeout(sys, 0.22f);
        AXError err = AXUIElementCopyElementAtPosition(sys, (float)pt.x, (float)pt.y, &hitElem);
        CFRelease(sys);

        if (err != kAXErrorSuccess || !hitElem) {
            hitElem = NULL;
            continue;
        }

        AXUIElementSetMessagingTimeout(hitElem, 0.22f);
        pid_t elemPid = 0;
        AXUIElementGetPid(hitElem, &elemPid);
        if (elemPid == getpid()) {
            CFRelease(hitElem);
            return lt_json_encode(@{ @"status": @"positionUnresolved" });
        }
        if (lt_ax_is_protected(hitElem)) {
            CFRelease(hitElem);
            return lt_json_encode(@{ @"status": @"blockedSensitive", @"appId": appId ?: [NSNull null] });
        }

        // 1. Try direct verified parameterized range mapping at cursor
        charRange = CFRangeMake(0, 0);
        charBounds = CGRectZero;
        hasCharBounds = false;
        hasRange = lt_ax_has_verified_range_at_point(hitElem, pt, &charRange, &charBounds, &hasCharBounds);

        // 2. If direct element didn't resolve a verified character range, walk up to 5 levels / 40 overlapping nodes!
        if (!hasRange) {
            int budget = 40;
            pid_t targetPid = elemPid > 0 ? elemPid : winHit.pid;
            AXUIElementRef deepChild = lt_find_deepest_text_child_retained(hitElem, pt, targetPid, 1, &budget);
            if (deepChild) {
                CFRelease(hitElem);
                hitElem = deepChild;
                hasRange = lt_ax_has_verified_range_at_point(hitElem, pt, &charRange, &charBounds, &hasCharBounds);
            }
        }

        role = lt_ax_string(hitElem, kAXRoleAttribute) ?: @"";
        elemRect = CGRectZero;
        hasElemRect = lt_ax_frame(hitElem, &elemRect);

        if (hasRange) {
            break;
        }

        // Check if we hit a genuine short control/heading label (if so, no need to sleep/retry)
        NSString *candLabel = [lt_best_element_text(hitElem, role)
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (candLabel.length > 0 && candLabel.length <= 180 &&
            (!hasElemRect || elemRect.size.height <= 96.0)) {
            break;
        }

        // If a lazy browser/Electron tab only returned an unpopulated container (`AXWebArea`, `AXGroup`,
        // `AXScrollArea`, `AXWindow`) while its renderer serializes the DOM AX tree, retry after 45~60ms!
        if (!lt_is_bare_ax_container_role(role)) {
            break;
        }
    }

    if (!hitElem) {
        return lt_json_encode(@{ @"status": @"positionUnresolved", @"appId": appId ?: [NSNull null] });
    }

    if (hasRange && charRange.length > 0 && charRange.length <= 128) {
        CFIndex totalLen = lt_ax_char_count(hitElem);
        CFIndex winStart = charRange.location > 900 ? (charRange.location - 900) : 0;
        CFIndex winLen = 1800;
        if (totalLen > 0 && winStart + winLen > totalLen) {
            winLen = totalLen - winStart;
        }

        NSString *windowText = nil;
        if (winLen > 0) {
            windowText = lt_ax_string_for_range(hitElem, CFRangeMake(winStart, winLen));
        }
        if (!windowText || windowText.length == 0) {
            NSString *fullVal = lt_best_element_text(hitElem, role);
            if (fullVal.length > 0 && charRange.location < (CFIndex)fullVal.length) {
                winStart = 0;
                totalLen = (CFIndex)fullVal.length;
                windowText = fullVal.length > 2000 ? [fullVal substringToIndex:2000] : fullVal;
            }
        }

        if (windowText.length > 0 && charRange.location >= winStart) {
            NSInteger localOffset = charRange.location - winStart;
            NSInteger localLen = charRange.length;

            // Compute exact bounding box of the full enclosing word so popup anchoring & dwell hold
            // match the hovered word rather than a 1-char glyph or the entire container element.
            CGRect wordBounds = CGRectZero;
            bool hasWordBounds = false;
            CFRange localWordRange = CFRangeMake(0, 0);
            if (lt_utf16_word_range_at(windowText, localOffset, localLen, &localWordRange)) {
                CFRange absWordRange = CFRangeMake(winStart + localWordRange.location, localWordRange.length);
                CGRect wb = CGRectZero;
                if (lt_ax_bounds_for_range(hitElem, absWordRange, &wb) &&
                    CGRectContainsPoint(CGRectInset(wb, -24.0, -14.0), pt)) {
                    wordBounds = wb;
                    hasWordBounds = true;
                }
            }

            // Check if leaf text is short/fragmented -> climb 1~2 parent paragraph nodes for full sentence!
            NSDictionary *paraAgg = nil;
            if (windowText.length < 240 && winStart == 0) {
                paraAgg = lt_try_aggregate_parent_paragraph(hitElem, localOffset);
            }

            NSMutableDictionary *resp = [@{
                @"status": @"rangeResolved",
                @"role": role,
                @"windowText": windowText,
                @"windowStart": @(winStart),
                @"elementTotal": totalLen >= 0 ? @(totalLen) : [NSNull null],
                @"hitOffset": @(localOffset),
                @"hitLength": @(localLen),
                @"appId": appId ?: [NSNull null]
            } mutableCopy];

            if (paraAgg) {
                resp[@"paragraphText"] = paraAgg[@"paragraphText"];
                resp[@"paragraphHitOffset"] = paraAgg[@"paragraphHitOffset"];
            }
            if (hasWordBounds) {
                resp[@"wordRect"] = @{
                    @"x": @(wordBounds.origin.x),
                    @"y": @(wordBounds.origin.y),
                    @"width": @(wordBounds.size.width),
                    @"height": @(wordBounds.size.height)
                };
            }
            if (hasCharBounds) {
                resp[@"charRect"] = @{
                    @"x": @(charBounds.origin.x),
                    @"y": @(charBounds.origin.y),
                    @"width": @(charBounds.size.width),
                    @"height": @(charBounds.size.height)
                };
            }
            if (hasElemRect) {
                resp[@"elemRect"] = @{
                    @"x": @(elemRect.origin.x),
                    @"y": @(elemRect.origin.y),
                    @"width": @(elemRect.size.width),
                    @"height": @(elemRect.size.height)
                };
            }
            CGRect primaryRect = hasWordBounds ? wordBounds : (hasCharBounds ? charBounds : elemRect);
            if (hasWordBounds || hasCharBounds) {
                resp[@"rect"] = @{
                    @"x": @(primaryRect.origin.x),
                    @"y": @(primaryRect.origin.y),
                    @"width": @(primaryRect.size.width),
                    @"height": @(primaryRect.size.height)
                };
            }

            CFRelease(hitElem);
            return lt_json_encode(resp);
        }
    }

    // 3. Bounded short control / link / heading / button label fallback
    NSString *labelText = lt_best_element_text(hitElem, role);
    NSString *trimmedLabel = [labelText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    CFRelease(hitElem);

    if (trimmedLabel.length > 0 && trimmedLabel.length <= 180 &&
        (!hasElemRect || (elemRect.size.height <= 96.0 && CGRectContainsPoint(CGRectInset(elemRect, -4.0, -4.0), pt)))) {
        NSMutableDictionary *resp = [@{
            @"status": @"labelResolved",
            @"role": role,
            @"label": trimmedLabel,
            @"appId": appId ?: [NSNull null]
        } mutableCopy];
        if (hasElemRect) {
            NSDictionary *rectDict = @{
                @"x": @(elemRect.origin.x),
                @"y": @(elemRect.origin.y),
                @"width": @(elemRect.size.width),
                @"height": @(elemRect.size.height)
            };
            resp[@"elemRect"] = rectDict;
            resp[@"rect"] = rectDict;
        }
        return lt_json_encode(resp);
    }

    return lt_json_encode(@{
        @"status": @"notSupported",
        @"appId": appId ?: [NSNull null]
    });
}

// ============================================================================
// Local Offline Apple Vision OCR (Zero Cooldown, Language Correction On, No 1px Drop)
// ============================================================================

static NSArray<NSDictionary *> *lt_run_vision_ocr(CGImageRef cgImage, CGRect screenRegion) {
    if (!cgImage) return @[];

    VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
    request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    request.usesLanguageCorrection = YES;
    request.recognitionLanguages = @[@"en-US", @"zh-Hans", @"zh-Hant"];

    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImage options:@{}];
    NSError *err = nil;
    if (![handler performRequests:@[request] error:&err] || err) {
        return @[];
    }

    NSMutableArray<NSDictionary *> *outLines = [NSMutableArray array];
    for (VNRecognizedTextObservation *obs in (request.results ?: @[])) {
        VNRecognizedText *cand = [[obs topCandidates:1] firstObject];
        if (!cand || cand.string.length == 0) continue;

        NSString *lineStr = cand.string;
        float conf = cand.confidence;

        NSMutableArray<NSDictionary *> *rawWords = [NSMutableArray array];
        [lineStr enumerateSubstringsInRange:NSMakeRange(0, lineStr.length)
                                    options:NSStringEnumerationByWords
                                 usingBlock:^(NSString *substring, NSRange wordRange, NSRange enclosingRange, BOOL *stop) {
            (void)enclosingRange;
            (void)stop;
            if (!substring || substring.length == 0) return;
            NSError *boxErr = nil;
            VNRectangleObservation *boxObs = [cand boundingBoxForRange:wordRange error:&boxErr];
            CGRect normBox = (boxObs && !boxErr) ? boxObs.boundingBox : obs.boundingBox;

            // Vision normalized rect uses bottom-left origin (0..1); convert to top-left screen coordinates!
            double wx = screenRegion.origin.x + normBox.origin.x * screenRegion.size.width;
            double wy = screenRegion.origin.y + (1.0 - normBox.origin.y - normBox.size.height) * screenRegion.size.height;
            double ww = normBox.size.width * screenRegion.size.width;
            double wh = normBox.size.height * screenRegion.size.height;

            [rawWords addObject:@{
                @"text": substring,
                @"rangeLoc": @(wordRange.location),
                @"rangeEnd": @(NSMaxRange(wordRange)),
                @"x": @(wx),
                @"y": @(wy),
                @"w": @(ww),
                @"h": @(wh)
            }];
        }];

        if (rawWords.count == 0) continue;

        NSMutableArray<NSDictionary *> *finalWords = [NSMutableArray arrayWithCapacity:rawWords.count];
        for (NSUInteger idx = 0; idx < rawWords.count; idx++) {
            NSDictionary *item = rawWords[idx];
            NSUInteger endLoc = [item[@"rangeEnd"] unsignedIntegerValue];
            NSUInteger nextStart = (idx + 1 < rawWords.count)
                ? [rawWords[idx + 1][@"rangeLoc"] unsignedIntegerValue]
                : lineStr.length;

            NSString *trailing = @"";
            if (nextStart > endLoc && nextStart <= lineStr.length) {
                trailing = [[lineStr substringWithRange:NSMakeRange(endLoc, nextStart - endLoc)]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            }

            [finalWords addObject:@{
                @"text": item[@"text"],
                @"trailing": trailing ?: @"",
                @"confidence": @(conf),
                @"rect": @{
                    @"x": item[@"x"],
                    @"y": item[@"y"],
                    @"width": item[@"w"],
                    @"height": item[@"h"]
                }
            }];
        }

        [outLines addObject:@{
            @"text": lineStr,
            @"words": finalWords
        }];
    }

    return outLines;
}

static bool lt_display_bounds_for_point(CGPoint pt, CGRect *outBounds, double *outScale) {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) == kCGErrorSuccess && count > 0) {
        CGDirectDisplayID displays[32];
        uint32_t cap = count > 32 ? 32 : count;
        if (CGGetActiveDisplayList(cap, displays, &cap) == kCGErrorSuccess) {
            for (uint32_t i = 0; i < cap; i++) {
                CGRect b = CGDisplayBounds(displays[i]);
                if (CGRectContainsPoint(b, pt) && b.size.width > 0) {
                    if (outBounds) *outBounds = b;
                    if (outScale) *outScale = (double)CGDisplayPixelsWide(displays[i]) / b.size.width;
                    return true;
                }
            }
        }
    }
    return false;
}

static double lt_display_scale_for_point(CGPoint pt) {
    double scale = 2.0;
    lt_display_bounds_for_point(pt, NULL, &scale);
    return scale;
}

static CGImageRef lt_sck_capture_window_rect(
    uint32_t targetWinId,
    CGPoint anchorPt,
    CGRect desiredScreenRect,
    CGRect *outActualScreenRect
) {
    __block SCShareableContent *shareable = nil;
    dispatch_semaphore_t semContent = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
        if (!error) shareable = content;
        dispatch_semaphore_signal(semContent);
    }];
    dispatch_semaphore_wait(semContent, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    if (!shareable) return NULL;

    SCWindow *targetWin = nil;
    for (SCWindow *w in shareable.windows) {
        if (w.windowID == targetWinId) {
            targetWin = w;
            break;
        }
    }
    if (!targetWin) return NULL;

    CGRect screenClippedRect = CGRectIntersection(desiredScreenRect, targetWin.frame);
    CGRect displayBounds = CGRectZero;
    double scale = 2.0;
    if (lt_display_bounds_for_point(anchorPt, &displayBounds, &scale)) {
        screenClippedRect = CGRectIntersection(screenClippedRect, displayBounds);
    }
    if (CGRectIsNull(screenClippedRect) || screenClippedRect.size.width < 8.0 || screenClippedRect.size.height < 8.0) {
        return NULL;
    }

    CGRect localRect = CGRectMake(
        screenClippedRect.origin.x - targetWin.frame.origin.x,
        screenClippedRect.origin.y - targetWin.frame.origin.y,
        screenClippedRect.size.width,
        screenClippedRect.size.height
    );
    if (localRect.size.width < 4.0 || localRect.size.height < 4.0) return NULL;

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:targetWin];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    cfg.sourceRect = localRect;
    cfg.width = (size_t)ceil(localRect.size.width * scale);
    cfg.height = (size_t)ceil(localRect.size.height * scale);
    cfg.showsCursor = NO;
    cfg.capturesAudio = NO;

    __block CGImageRef captured = NULL;
    dispatch_semaphore_t semShot = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:filter
                                  configuration:cfg
                              completionHandler:^(CGImageRef sampleBuffer, NSError *error) {
        if (!error && sampleBuffer) {
            captured = CGImageRetain(sampleBuffer);
        }
        dispatch_semaphore_signal(semShot);
    }];
    dispatch_semaphore_wait(semShot, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    if (captured && outActualScreenRect) {
        *outActualScreenRect = screenClippedRect;
    }
    return captured;
}

static CGImageRef lt_sck_capture_display_region(CGRect screenRegion) {
    __block SCShareableContent *shareable = nil;
    dispatch_semaphore_t semContent = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
        if (!error) shareable = content;
        dispatch_semaphore_signal(semContent);
    }];
    dispatch_semaphore_wait(semContent, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    if (!shareable || shareable.displays.count == 0) return NULL;

    CGPoint center = CGPointMake(CGRectGetMidX(screenRegion), CGRectGetMidY(screenRegion));
    SCDisplay *targetDisplay = shareable.displays.firstObject;
    for (SCDisplay *d in shareable.displays) {
        if (CGRectContainsPoint(d.frame, center)) {
            targetDisplay = d;
            break;
        }
    }

    pid_t selfPid = getpid();
    NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
    for (SCWindow *w in shareable.windows) {
        if (w.owningApplication.processID == selfPid || (g_PopupWindowNumber != 0 && w.windowID == g_PopupWindowNumber)) {
            [excluded addObject:w];
        }
    }

    CGRect clipped = CGRectIntersection(screenRegion, targetDisplay.frame);
    if (CGRectIsNull(clipped) || clipped.size.width < 4.0 || clipped.size.height < 4.0) return NULL;

    CGRect localRect = CGRectMake(
        clipped.origin.x - targetDisplay.frame.origin.x,
        clipped.origin.y - targetDisplay.frame.origin.y,
        clipped.size.width,
        clipped.size.height
    );
    double scale = lt_display_scale_for_point(center);

    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:targetDisplay excludingWindows:excluded];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    cfg.sourceRect = localRect;
    cfg.width = (size_t)ceil(localRect.size.width * scale);
    cfg.height = (size_t)ceil(localRect.size.height * scale);
    cfg.showsCursor = NO;
    cfg.capturesAudio = NO;

    __block CGImageRef captured = NULL;
    dispatch_semaphore_t semShot = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:filter
                                  configuration:cfg
                              completionHandler:^(CGImageRef sampleBuffer, NSError *error) {
        if (!error && sampleBuffer) {
            captured = CGImageRetain(sampleBuffer);
        }
        dispatch_semaphore_signal(semShot);
    }];
    dispatch_semaphore_wait(semShot, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    return captured;
}

char *lt_macos_ocr_at_point_json(double x, double y, bool sentence_mode) {
    if (!CGPreflightScreenCaptureAccess()) {
        return lt_json_encode(@{ @"status": @"permissionDenied" });
    }

    CGPoint pt = CGPointMake(x, y);
    LTWindowHit winHit = lt_topmost_window_at(pt);
    if (!winHit.valid) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    double halfW = sentence_mode ? 540.0 : 320.0;
    double halfH = sentence_mode ? 180.0 : 90.0;
    CGRect desired = CGRectMake(pt.x - halfW, pt.y - halfH, halfW * 2.0, halfH * 2.0);
    CGRect clipped = CGRectIntersection(desired, winHit.bounds);
    if (CGRectIsNull(clipped) || clipped.size.width < 8 || clipped.size.height < 8) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    CGRect actualRegion = clipped;
    NSArray<NSDictionary *> *lines = @[];
    CGImageRef img = lt_sck_capture_window_rect(winHit.window_id, pt, clipped, &actualRegion);
    if (img) {
        if (CGImageGetWidth(img) >= 4 && CGImageGetHeight(img) >= 4) {
            lines = lt_run_vision_ocr(img, actualRegion);
        }
        CFRelease(img);
    }

    // Fallback to composited display capture when `winHit.window_id` is a transparent overlay/helper
    // child window sitting above the actual content window.
    if (lines.count == 0) {
        CGImageRef dispImg = lt_sck_capture_display_region(clipped);
        if (dispImg) {
            if (CGImageGetWidth(dispImg) >= 4 && CGImageGetHeight(dispImg) >= 4) {
                lines = lt_run_vision_ocr(dispImg, clipped);
            }
            CFRelease(dispImg);
        }
    }

    if (lines.count == 0) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    NSString *appId = lt_bundle_id_for_pid(winHit.pid);
    return lt_json_encode(@{
        @"status": @"ok",
        @"lines": lines,
        @"appId": appId ?: [NSNull null]
    });
}

char *lt_macos_ocr_region_json(double x, double y, double w, double h) {
    if (!CGPreflightScreenCaptureAccess()) {
        return lt_json_encode(@{ @"status": @"permissionDenied" });
    }
    CGRect region = CGRectMake(x, y, w, h);
    if (region.size.width < 6 || region.size.height < 6) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    CGImageRef img = lt_sck_capture_display_region(region);
    if (!img) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    NSArray<NSDictionary *> *lines = lt_run_vision_ocr(img, region);
    CFRelease(img);

    return lt_json_encode(@{
        @"status": @"ok",
        @"lines": lines
    });
}

bool lt_macos_capture_region_rgba(
    double x,
    double y,
    double w,
    double h,
    bool encode_jpeg,
    uint8_t **out_rgba,
    uint32_t *out_pw,
    uint32_t *out_ph,
    uint8_t **out_jpeg,
    size_t *out_jpeg_len
) {
    if (out_rgba) *out_rgba = NULL;
    if (out_pw) *out_pw = 0;
    if (out_ph) *out_ph = 0;
    if (out_jpeg) *out_jpeg = NULL;
    if (out_jpeg_len) *out_jpeg_len = 0;

    if (!out_rgba || !out_pw || !out_ph) return false;
    if (!CGPreflightScreenCaptureAccess()) return false;

    CGRect region = CGRectMake(x, y, w, h);
    if (region.size.width < 4.0 || region.size.height < 4.0) return false;

    CGImageRef img = lt_sck_capture_display_region(region);
    if (!img) return false;

    size_t pw = CGImageGetWidth(img);
    size_t ph = CGImageGetHeight(img);
    if (pw < 4 || ph < 4) {
        CFRelease(img);
        return false;
    }

    size_t byteCount = pw * ph * 4;
    uint8_t *rgba = (uint8_t *)malloc(byteCount);
    if (!rgba) {
        CFRelease(img);
        return false;
    }

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        rgba,
        pw,
        ph,
        8,
        pw * 4,
        cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    if (!ctx) {
        if (cs) CGColorSpaceRelease(cs);
        free(rgba);
        CFRelease(img);
        return false;
    }

    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph), img);
    CGContextRelease(ctx);
    if (cs) CGColorSpaceRelease(cs);

    if (encode_jpeg && out_jpeg && out_jpeg_len) {
        @autoreleasepool {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
            NSData *jpegData = [rep representationUsingType:NSBitmapImageFileTypeJPEG
                                                 properties:@{ NSImageCompressionFactor: @(0.90) }];
            if (jpegData && jpegData.length > 0) {
                uint8_t *jbuf = (uint8_t *)malloc(jpegData.length);
                if (jbuf) {
                    memcpy(jbuf, jpegData.bytes, jpegData.length);
                    *out_jpeg = jbuf;
                    *out_jpeg_len = jpegData.length;
                }
            }
        }
    }

    CFRelease(img);
    *out_rgba = rgba;
    *out_pw = (uint32_t)pw;
    *out_ph = (uint32_t)ph;
    return true;
}

char *lt_macos_ocr_rgba_json(
    const uint8_t *rgba,
    uint32_t pw,
    uint32_t ph,
    double x,
    double y,
    double w,
    double h
) {
    if (!rgba || pw < 4 || ph < 4 || w < 4.0 || h < 4.0) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    size_t byteCount = (size_t)pw * (size_t)ph * 4;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgba, byteCount, NULL);
    if (!cs || !provider) {
        if (provider) CGDataProviderRelease(provider);
        if (cs) CGColorSpaceRelease(cs);
        return lt_json_encode(@{ @"status": @"noText" });
    }

    CGImageRef img = CGImageCreate(
        pw,
        ph,
        8,
        32,
        (size_t)pw * 4,
        cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
        provider,
        NULL,
        false,
        kCGRenderingIntentDefault
    );
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);

    if (!img) {
        return lt_json_encode(@{ @"status": @"noText" });
    }

    CGRect region = CGRectMake(x, y, w, h);
    NSArray<NSDictionary *> *lines = lt_run_vision_ocr(img, region);
    CFRelease(img);

    return lt_json_encode(@{
        @"status": @"ok",
        @"lines": lines
    });
}

// ============================================================================
// Non-Activating Popup Window Controls (Safe Associated-Object Hook, No Isa-Swizzle)
// ============================================================================

static const char kLTPreventActivationAssocKey = 0;
static const char kLTGlassBackdropAssocKey = 0;
static const CGFloat kLTPopupCornerRadius = 16.0;

@protocol LTNativeGlassEffectViewProtocol <NSObject>
@property (nonatomic) NSInteger style;
@property (nonatomic) CGFloat cornerRadius;
@property (nullable, nonatomic, copy) NSColor *tintColor;
@end

// Rust links this object with -nodefaultlibs, so clang's
// ___isPlatformVersionAtLeast (emitted by @available) is undefined.
// Compare NSProcessInfo instead; the body only uses NSClassFromString.
static BOOL lt_macos_version_at_least(NSInteger major, NSInteger minor) {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion != major) {
        return version.majorVersion > major;
    }
    return version.minorVersion >= minor;
}

static void lt_attach_native_glass_if_needed(NSWindow *win) {
    if (!win) return;
    NSView *rootView = [win contentView];
    if (!rootView) return;

    NSView *existing = objc_getAssociatedObject(win, &kLTGlassBackdropAssocKey);
    if (existing && [existing superview] == rootView) {
        return;
    }

    // Keep WKWebView transparent and clipped to matching continuous rounded corners
    NSView *firstWebView = nil;
    for (NSView *sub in [rootView subviews]) {
        if (!firstWebView) {
            firstWebView = sub;
        }
        [sub setWantsLayer:YES];
        if (sub.layer) {
            sub.layer.cornerRadius = kLTPopupCornerRadius;
            sub.layer.cornerCurve = kCACornerCurveContinuous;
            sub.layer.masksToBounds = YES;
            sub.layer.backgroundColor = [[NSColor clearColor] CGColor];
        }
        @try {
            [sub setValue:@NO forKey:@"drawsBackground"];
        } @catch (__unused NSException *ex) {}
    }

    NSView *glassBackdrop = nil;
    if (lt_macos_version_at_least(26, 0)) {
        Class glassCls = NSClassFromString(@"NSGlassEffectView");
        if (glassCls) {
            NSView<LTNativeGlassEffectViewProtocol> *glass =
                (NSView<LTNativeGlassEffectViewProtocol> *)[[glassCls alloc] initWithFrame:rootView.bounds];
            glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            glass.style = 0; // NSGlassEffectViewStyleRegular
            glass.cornerRadius = kLTPopupCornerRadius;
            // Anchor Liquid Glass luminance to system Light/Dark appearance so WKWebView CSS
            // text colors always maintain high legibility regardless of what window sits behind.
            glass.tintColor = [NSColor colorWithName:nil dynamicProvider:^NSColor * _Nonnull(NSAppearance * _Nonnull appearance) {
                NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
                    NSAppearanceNameAqua,
                    NSAppearanceNameDarkAqua
                ]];
                if ([match isEqualToString:NSAppearanceNameDarkAqua]) {
                    return [NSColor colorWithSRGBRed:0.08 green:0.09 blue:0.12 alpha:0.54];
                }
                return [NSColor colorWithSRGBRed:0.98 green:0.99 blue:1.0 alpha:0.48];
            }];
            glassBackdrop = glass;
        }
    }

    // Automatic fallback for macOS 14 / 15 before Liquid Glass
    if (!glassBackdrop) {
        NSVisualEffectView *vfx = [[NSVisualEffectView alloc] initWithFrame:rootView.bounds];
        vfx.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        vfx.material = NSVisualEffectMaterialPopover;
        vfx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        vfx.state = NSVisualEffectStateActive;
        vfx.wantsLayer = YES;
        vfx.layer.cornerRadius = kLTPopupCornerRadius;
        vfx.layer.cornerCurve = kCACornerCurveContinuous;
        vfx.layer.masksToBounds = YES;
        glassBackdrop = vfx;
    }

    if (firstWebView) {
        [rootView addSubview:glassBackdrop positioned:NSWindowBelow relativeTo:firstWebView];
    } else {
        [rootView addSubview:glassBackdrop];
    }
    objc_setAssociatedObject(win, &kLTGlassBackdropAssocKey, glassBackdrop, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void lt_install_nonactivating_hooks(NSWindow *win) {
    if (!win) return;
    objc_setAssociatedObject(win, &kLTPreventActivationAssocKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [win class]; // Base window class (e.g. TaoWindow), preserving any KVO subclass
        SEL preventsSel = NSSelectorFromString(@"_preventsActivation");
        Method existing = class_getInstanceMethod(cls, preventsSel);
        BOOL (*origImp)(id, SEL) = existing ? (BOOL (*)(id, SEL))method_getImplementation(existing) : NULL;
        IMP newImp = imp_implementationWithBlock(^BOOL(id selfObj) {
            NSNumber *flag = objc_getAssociatedObject(selfObj, &kLTPreventActivationAssocKey);
            if ([flag boolValue]) return YES;
            return origImp ? origImp(selfObj, preventsSel) : NO;
        });
        if (!class_addMethod(cls, preventsSel, newImp, "c@:")) {
            Method direct = class_getInstanceMethod(cls, preventsSel);
            if (direct) method_setImplementation(direct, newImp);
        }
    });
}

void lt_macos_configure_popup_window(void *ns_window_ptr) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_install_nonactivating_hooks(win);
        if ([win isKindOfClass:[NSPanel class]]) {
            [win setStyleMask:([win styleMask] | NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskBorderless)];
            [(NSPanel *)win setFloatingPanel:YES];
            [(NSPanel *)win setBecomesKeyOnlyIfNeeded:YES];
        }
        [win setLevel:NSPopUpMenuWindowLevel + 1];
        [win setHidesOnDeactivate:NO];
        [win setOpaque:NO];
        [win setBackgroundColor:[NSColor clearColor]];
        [win setHasShadow:YES];
        [win setAnimationBehavior:NSWindowAnimationBehaviorNone];
        [win setIgnoresMouseEvents:YES];
        [win setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces
                                  | NSWindowCollectionBehaviorFullScreenAuxiliary
                                  | NSWindowCollectionBehaviorIgnoresCycle
                                  | NSWindowCollectionBehaviorTransient)];
        lt_attach_native_glass_if_needed(win);
        g_PopupWindowNumber = (uint32_t)[win windowNumber];
    });
}

void lt_macos_present_popup_window(void *ns_window_ptr, double x, double y, double w, double h, bool interactive) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_attach_native_glass_if_needed(win);
        NSRect appKitRect = lt_topleft_rect_to_appkit(x, y, w, h);
        NSRect prevFrame = [win frame];
        bool sizeChanged = (fabs(prevFrame.size.width - appKitRect.size.width) > 0.5 ||
                            fabs(prevFrame.size.height - appKitRect.size.height) > 0.5);
        [win setAlphaValue:1.0];
        if ([win contentView]) {
            [[win contentView] setHidden:NO];
            for (NSView *sub in [[win contentView] subviews]) {
                [sub setHidden:NO];
            }
        }
        if (!NSEqualRects(prevFrame, appKitRect)) {
            [win setFrame:appKitRect display:YES animate:NO];
        }
        if (sizeChanged) {
            [win invalidateShadow];
        }
        [win setIgnoresMouseEvents:!interactive];
        [win orderFrontRegardless];
        g_PopupWindowNumber = (uint32_t)[win windowNumber];
    });
}

void lt_macos_set_popup_interactive(void *ns_window_ptr, bool interactive) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        [win setIgnoresMouseEvents:!interactive];
    });
}

void lt_macos_hide_popup_window(void *ns_window_ptr) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        [win setIgnoresMouseEvents:YES];
        [win orderOut:nil];
    });
}

static void lt_make_webview_transparent(NSWindow *win) {
    if (!win) return;
    NSView *rootView = [win contentView];
    if (!rootView) return;
    [rootView setWantsLayer:YES];
    if (rootView.layer) {
        rootView.layer.backgroundColor = [[NSColor clearColor] CGColor];
    }
    for (NSView *sub in [rootView subviews]) {
        [sub setWantsLayer:YES];
        if (sub.layer) {
            sub.layer.backgroundColor = [[NSColor clearColor] CGColor];
        }
        @try {
            [sub setValue:@NO forKey:@"drawsBackground"];
        } @catch (__unused NSException *ex) {}
    }
}

void lt_macos_configure_overlay_window(void *ns_window_ptr) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_install_nonactivating_hooks(win);
        if ([win isKindOfClass:[NSPanel class]]) {
            [win setStyleMask:([win styleMask] | NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskBorderless)];
            [(NSPanel *)win setFloatingPanel:YES];
            [(NSPanel *)win setBecomesKeyOnlyIfNeeded:YES];
        }
        [win setLevel:NSPopUpMenuWindowLevel + 2];
        [win setHidesOnDeactivate:NO];
        [win setOpaque:NO];
        [win setBackgroundColor:[NSColor clearColor]];
        [win setHasShadow:NO];
        [win setAnimationBehavior:NSWindowAnimationBehaviorNone];
        [win setIgnoresMouseEvents:YES];
        [win setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces
                                  | NSWindowCollectionBehaviorFullScreenAuxiliary
                                  | NSWindowCollectionBehaviorIgnoresCycle
                                  | NSWindowCollectionBehaviorTransient)];
        lt_make_webview_transparent(win);
    });
}

void lt_macos_present_overlay_window(void *ns_window_ptr, double x, double y, double w, double h) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        lt_make_webview_transparent(win);
        NSRect appKitRect = lt_topleft_rect_to_appkit(x, y, w, h);
        NSRect prevFrame = [win frame];
        [win setAlphaValue:1.0];
        if ([win contentView]) {
            [[win contentView] setHidden:NO];
            for (NSView *sub in [[win contentView] subviews]) {
                [sub setHidden:NO];
            }
        }
        if (!NSEqualRects(prevFrame, appKitRect)) {
            [win setFrame:appKitRect display:YES animate:NO];
        }
        [win setIgnoresMouseEvents:NO];
        [win orderFrontRegardless];
    });
}

void lt_macos_hide_overlay_window(void *ns_window_ptr) {
    if (!ns_window_ptr) return;
    NSWindow *win = (__bridge NSWindow *)ns_window_ptr;
    dispatch_async(dispatch_get_main_queue(), ^{
        [win setIgnoresMouseEvents:YES];
        [win orderOut:nil];
    });
}
