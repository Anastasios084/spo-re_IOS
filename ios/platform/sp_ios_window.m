/*
 * sp_ios_window.m - UIKit host for the platform layer: the iOS counterpart of
 * runtime/platform/macos/src/sp_window.m, implementing the same sp_mac_* host API (include/sp_macos.h), so the
 * guest layer (runtime/platform/guest), the message queue (sp_queue.c, sp_input.c, sp_keymap.c) and the Metal
 * presenter run unchanged.
 *
 * Threading, as on macOS: the game runs on the main thread (ios/app/main.m starts it from a run-loop timer once
 * the scene is connected) and the PeekMessage pump (drain) runs the main run loop without blocking, which
 * delivers UIKit's touch, key and lifecycle events to the handlers below; they translate them to WM_* there.
 *
 * Screen: the one game view fills the scene's window. Guest units (the game's pixels) are view points x k, with k =
 * SPORE_IOS_SCALE (default: the Settings app's Interface Size, gk; the drawable is the panel's own pixels and the
 * present pass scales the game's frame to them). The guest screen is the safe area (left/right of the Dynamic Island) unless
 * SPORE_IOS_SAFE_AREA=0. Every game window is shown as macOS shows a fullscreen one: the client size the game
 * sets is fitted at its aspect into the screen (letterbox), and mouse coordinates map through that rectangle.
 *
 * Input:
 *   one finger            left button: a tap clicks, a drag drags (a press starts after 8 pt of movement or 0.15 s)
 *   two fingers           pan = middle-button drag (camera), pinch = mouse wheel (zoom), tap = right click
 *   three-finger tap      Esc
 *   hardware keyboard     UIKey HID usage -> Mac virtual key -> sp_input_key (Windows virtual keys via sp_keymap)
 *   mouse / trackpad      iPad pointer: absolute position, buttons, scroll wheel
 *   on-screen buttons     Esc and the software keyboard (in the safe-area margin)
 * The cursor is virtual: a touch puts it where the finger is, moves add the finger's motion, and SetCursorPos moves
 * it, so the game's warp-and-read-back camera drags (Spore's) work as with a mouse.
 * Our own code; no game code.
 */
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <math.h>
#include <stdatomic.h>
#include <string.h>
#include "sp_macos.h"

#ifndef WHEEL_DELTA
#define WHEEL_DELTA 120
#endif

/* ---- state -------------------------------------------------------------------------------------- */
@interface SPView : UIView
@property(nonatomic) sp_hwnd hwnd;
@property(nonatomic, readonly) CAMetalLayer *metalLayer;
@end

@interface SPTextProxy : UIView <UIKeyInput>
@property(nonatomic) UITextAutocorrectionType autocorrectionType;
@property(nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property(nonatomic) UITextSpellCheckingType spellCheckingType;
@property(nonatomic) UIKeyboardType keyboardType;
@property(nonatomic) UIReturnKeyType returnKeyType;
@property(nonatomic) UITextSmartQuotesType smartQuotesType;
@property(nonatomic) UITextSmartDashesType smartDashesType;
@property(nonatomic) UITextSmartInsertDeleteType smartInsertDeleteType;
@end

@interface SPRootController : UIViewController
@property(nonatomic) NSInteger wheelDir;
@property(nonatomic, strong) NSTimer *wheelTimer;
@end

typedef struct spwin {
    sp_hwnd h;
    int fs;                     /* the game asked for fullscreen (shown the same way) */
    int32_t lw, lh;             /* client size the game sees, guest units */
    CGRect content;             /* where that client is shown, view points */
} spwin;

#define MAXW 8
static spwin g_w[MAXW];
static UIWindow *g_window;
static SPRootController *g_root;
static SPView *g_view;          /* the game view (one: Spore has one top-level window) */
static SPTextProxy *g_text;
static UIStackView *g_overlay;  /* Esc, keyboard */
static UIStackView *g_tools;    /* camera mode, wheel + and - */
static id<MTLDevice> g_dev;
static int g_test_mode;
static int g_activated;         /* the game has been told it is active */
static int g_pending_activate;  /* ShowWindow(activate) asked for it; sent from the pump, as macOS does from the delegate */
static int g_foreground = 1;    /* the scene is active */
static int g_background;        /* the scene is in the background: the pump holds the game */
static _Atomic int g_waiting;
static int g_cursor_count;

static spwin *by_hwnd(sp_hwnd h) { for (int i = 0; i < MAXW; i++) if (g_w[i].h == h && h) return &g_w[i]; return NULL; }
static spwin *first_win(void) { for (int i = 0; i < MAXW; i++) if (g_w[i].h) return &g_w[i]; return NULL; }
static spwin *input_win(void)
{
    spwin *s = by_hwnd(g_view.hwnd);
    return s ? s : first_win();
}

static void stall_suspend(int on)
{
    static void (*fn)(int);
    static int looked;
    if (!looked) { fn = (void (*)(int))dlsym(RTLD_DEFAULT, "sg_core_stall_suspend"); looked = 1; }
    if (fn) fn(on);
}

static double now_s(void) { return CACurrentMediaTime(); }

/* ---- guest units and the client mapping ---------------------------------------------------------- */
static double g_k = 0;
static int g_safe = -1;
static int g_letterbox = 1;

/* The resolution scale (pixels per point) of the Settings app's Interface Size (ui_size): the size the game starts
 * at, and one of the widescreen sizes in its resolution list (sg_host_extra_modes). Spore draws its UI at a fixed
 * pixel size, so a lower resolution makes its UI larger on the glass.
 *   large   the smallest the game takes: 600 pixels tall (its minimum resolution is 800x600 [obs: platform-macos.md
 *           11.6]), the UI about 1.34x the size of small on a 402-point-tall iPhone
 *   medium  halfway between
 *   small   2 (two pixels per point)
 *   native  the panel's own pixels (3 on current iPhones), the sharpest
 * The player can pick any listed resolution in the game's options; this only sets the one it starts at. */
static double native_scale(void)
{
    double n = UIScreen.mainScreen.nativeScale;
    return n >= 1.0 ? n : 2.0;
}

static double ui_scale_for(NSString *v)
{
    CGRect b = UIScreen.mainScreen.bounds;
    double h = fmin(b.size.width, b.size.height);           /* landscape height, points */
    double large = h > 0 ? 600.0 / h : 2.0;
    if (large < 1.0) large = 1.0;                            /* iPads: at least one pixel per point */
    if (large > 2.0) large = 2.0;
    if ([v isEqualToString:@"native"]) return native_scale();
    if ([v isEqualToString:@"small"]) return 2.0;
    if ([v isEqualToString:@"medium"]) return (large + 2.0) / 2;
    return large;
}

static double ui_scale(void) { return ui_scale_for([NSUserDefaults.standardUserDefaults stringForKey:@"ui_size"]); }

/* Guest pixels per point: the guest screen (the desktop the game sees) is the panel's own pixels, so the game's
 * resolution list reaches the native size and a fullscreen mode below it is scaled up into the screen, as a
 * Windows desktop shows a lower fullscreen mode. SPORE_IOS_SCALE overrides it. Fixed at start. */
static double gk(void)
{
    if (g_k > 0) return g_k;
    const char *e = getenv("SPORE_IOS_SCALE");
    double k = e && *e ? atof(e) : native_scale();
    double max = UIScreen.mainScreen.nativeScale;
    if (!(k >= 1.0)) k = 1.0;
    if (max >= 1.0 && k > max) k = max;
    g_k = k;
    return k;
}

/* SPORE_IOS_SAFE_AREA: 2 (default) = the safe area left and right: clear of the Dynamic Island on one side and of
 * the rounded display corners on both (the corners cut off and swallow taps on the game's corner buttons
 * otherwise [obs: the player on an iPhone 17 with mode 1]); 1 = clear of the island's side only, edge to edge on the
 * other; 0 = the whole screen. */
static int safe_mode(void)
{
    if (g_safe < 0) {
        const char *e = getenv("SPORE_IOS_SAFE_AREA");
        g_safe = e && *e ? atoi(e) : 2;
        if (g_safe < 0 || g_safe > 2) g_safe = 2;
    }
    return g_safe;
}

/* The side the Dynamic Island is on: -1 left, +1 right, 0 unknown. In landscape-right (the device's top to the
 * left) it is on the left. */
static int island_side(void)
{
    UIWindowScene *sc = g_window.windowScene;
    UIInterfaceOrientation o = sc ? sc.effectiveGeometry.interfaceOrientation : UIInterfaceOrientationUnknown;
    if (o == UIInterfaceOrientationLandscapeRight) return -1;
    if (o == UIInterfaceOrientationLandscapeLeft) return 1;
    return 0;
}

/* The guest screen, view points. Landscape iPhones report the same inset on both sides (the island's width plus
 * margin), but only one side has the island: by default the game keeps clear of that side only and uses the rest
 * of the screen edge to edge, full height (the home indicator floats over it, as in other fullscreen games). The
 * size is the same in both landscape orientations; only its side moves. iPads have no insets: the whole screen. */
static CGRect screen_rect_pt(void)
{
    CGRect b = g_view ? g_view.bounds : (g_window ? g_window.bounds : UIScreen.mainScreen.bounds);
    int m = safe_mode();
    if (!m || !g_view) return b;
    UIEdgeInsets in = g_view.safeAreaInsets;
    CGFloat l = in.left, r = in.right;
    if (m == 1) {
        CGFloat inset = fmax(in.left, in.right);
        int side = island_side();
        if (side < 0) l = inset, r = 0;
        else if (side > 0) l = 0, r = inset;
    }
    CGRect a = CGRectMake(l, 0, b.size.width - l - r, b.size.height);
    return a.size.width >= 64 ? a : b;
}

static void screen_size_guest(int32_t *w, int32_t *h)
{
    CGRect r = screen_rect_pt();
    double k = gk();
    *w = (int32_t)lround(r.size.width * k);
    *h = (int32_t)lround(r.size.height * k);
    if (*w < 1) *w = 1;
    if (*h < 1) *h = 1;
}

/* Recomputes s->content from the view and tells the layer (key "sporeContentRect", as on macOS). */
static void layout(spwin *s)
{
    if (!g_view) return;
    CGSize b = g_view.bounds.size;
    CGRect a = screen_rect_pt();
    double px = gk();
    if (s->lw < 1 || s->lh < 1) screen_size_guest(&s->lw, &s->lh);
    if (!g_letterbox) {
        s->content = a;
    } else {
        double ax = round(a.origin.x * px), ay = round(a.origin.y * px);
        double W = round(a.size.width * px), H = round(a.size.height * px);
        double f = fmin(W / s->lw, H / s->lh);
        double cw = fmin(W, round(s->lw * f)), ch = fmin(H, round(s->lh * f));
        double ox = ax + floor((W - cw) / 2), oy = ay + floor((H - ch) / 2);
        s->content = CGRectMake(ox / px, oy / px, cw / px, ch / px);
    }
    CAMetalLayer *l = g_view.metalLayer;
    int whole = s->content.origin.x == 0 && s->content.origin.y == 0 && s->content.size.width == b.width &&
                s->content.size.height == b.height;
    if (whole || b.width <= 0 || b.height <= 0) [l setValue:nil forKey:@"sporeContentRect"];
    else
        [l setValue:[NSValue valueWithCGRect:CGRectMake(s->content.origin.x / b.width, s->content.origin.y / b.height,
                                                        s->content.size.width / b.width, s->content.size.height / b.height)]
             forKey:@"sporeContentRect"];
}

/* The client is at the guest screen's origin, as a Windows fullscreen window. */
static void client_screen_rect(spwin *s, int32_t *x, int32_t *y, int32_t *w, int32_t *h)
{
    *x = 0;
    *y = 0;
    *w = s->lw;
    *h = s->lh;
}

static void report_rect(spwin *s)
{
    int32_t x, y, w, h;
    layout(s);
    client_screen_rect(s, &x, &y, &w, &h);
    sp_window_rect_changed(s->h, x, y, w, h);
}

/* View point -> client point (guest units). */
static void view_to_client(spwin *s, CGPoint p, double *cx, double *cy)
{
    double sx = s->content.size.width > 0 ? s->lw / s->content.size.width : 1.0;
    double sy = s->content.size.height > 0 ? s->lh / s->content.size.height : 1.0;
    *cx = (p.x - s->content.origin.x) * sx;
    *cy = (p.y - s->content.origin.y) * sy;
}

/* ---- host hooks ---------------------------------------------------------------------------------- */
static void hk_c2s(void *c, sp_hwnd h, int32_t *x, int32_t *y)
{
    (void)c;
    spwin *s = by_hwnd(h); if (!s) return;
    int32_t cx, cy, cw, ch; client_screen_rect(s, &cx, &cy, &cw, &ch);
    *x += cx; *y += cy;
}
static void hk_s2c(void *c, sp_hwnd h, int32_t *x, int32_t *y)
{
    (void)c;
    spwin *s = by_hwnd(h); if (!s) return;
    int32_t cx, cy, cw, ch; client_screen_rect(s, &cx, &cy, &cw, &ch);
    *x -= cx; *y -= cy;
}
static void hk_size(void *c, sp_hwnd h, int32_t *w, int32_t *hh)
{
    (void)c;
    spwin *s = by_hwnd(h); if (!s) return;
    *w = s->lw; *hh = s->lh;
}
static void hk_wake(void *c)
{
    (void)c;
    if (atomic_load(&g_waiting)) CFRunLoopWakeUp(CFRunLoopGetMain());
}
static void hk_destroy(void *c, sp_hwnd h)
{
    (void)c;
    spwin *s = by_hwnd(h); if (!s) return;
    s->h = 0;
    if (g_view.hwnd == h) {
        spwin *o = first_win();
        g_view.hwnd = o ? o->h : 0;
    }
}

/* ---- text input stand-ins (the core is sp_textinput.inc, compiled by the guest layer's sgp_imm.c) -------- */
__attribute__((weak)) int sp_ti_wants_key(uint16_t kvk, int cmd_or_ctrl) { (void)kvk; (void)cmd_or_ctrl; return 0; }
__attribute__((weak)) void sp_ti_key_begin(void) {}
__attribute__((weak)) int sp_ti_key_end(uint16_t kvk, int action, const uint16_t *chars, int n)
{ (void)kvk; (void)action; (void)chars; (void)n; return 0; }
__attribute__((weak)) void sp_ti_insert(const uint16_t *s, int n) { (void)s; (void)n; }
__attribute__((weak)) void sp_ti_set_discard_hook(void (*fn)(void)) { (void)fn; }
void sp_mac_set_text_test(int on) { (void)on; }

int sgp_host_close_request(sp_hwnd h, const char *source);
__attribute__((weak)) int sgp_host_close_request(sp_hwnd h, const char *source)
{
    (void)source;
    sp_window_close_request(h);
    return 1;
}

/* ---- the software keyboard -------------------------------------------------------------------------------
 * Shown when a left click lands where the game shows the I-beam cursor (a text field), hidden by a click anywhere
 * else and by Return; the keyboard button toggles it by hand. SPORE_IOS_AUTO_KEYBOARD=0 leaves it to the button,
 * SPORE_IOS_KEYBOARD_TRACE=1 logs the cursor shapes and the decisions. */
static uint32_t g_shape;            /* the game's cursor shape (IDC_*) */
static uint32_t g_shape_at_press;   /* ... when the left button went down */
static int g_kb_auto = -1, g_kb_trace;

static int kb_auto(void)
{
    if (g_kb_auto < 0) {
        const char *e = getenv("SPORE_IOS_AUTO_KEYBOARD");
        g_kb_auto = !(e && *e == '0');
        e = getenv("SPORE_IOS_KEYBOARD_TRACE");
        g_kb_trace = e && *e && *e != '0';
    }
    return g_kb_auto;
}

static void keyboard_show(int on)
{
    if (!g_text || !g_view) return;
    if (on && !g_text.isFirstResponder) [g_text becomeFirstResponder];
    else if (!on && g_text.isFirstResponder) { [g_text resignFirstResponder]; [g_view becomeFirstResponder]; }
}

static void keyboard_after_click(void)
{
    if (!kb_auto()) return;
    int text = g_shape_at_press == 32513 && g_shape == 32513;
    if (g_kb_trace) fprintf(stderr, "sp_ios: click on cursor %u: keyboard %s\n", g_shape, text ? "up" : "down");
    keyboard_show(text);
}

/* ---- the virtual cursor and mouse output ----------------------------------------------------------- */
static double g_cx, g_cy;          /* cursor, client units (fractional: touch motion accumulates exactly) */
static int g_buttons;              /* buttons held (bit per SP_MB_*) */
static int g_cursor_scripted;      /* SPORE_INPUT_SCRIPT drives the cursor */
static double g_last_click_t, g_last_click_x, g_last_click_y;
static int g_last_click_n;

static void clamp_cursor(spwin *s)
{
    if (g_cx < 0) g_cx = 0;
    if (g_cy < 0) g_cy = 0;
    if (g_cx > s->lw - 1) g_cx = s->lw - 1;
    if (g_cy > s->lh - 1) g_cy = s->lh - 1;
}

static void mouse_to(spwin *s, double cx, double cy)
{
    g_cx = cx, g_cy = cy;
    clamp_cursor(s);
    sp_input_mouse_move(s->h, (int32_t)floor(g_cx), (int32_t)floor(g_cy));
}

static void mouse_by(spwin *s, double dx, double dy) { mouse_to(s, g_cx + dx, g_cy + dy); }

static void button(spwin *s, int b, int down)
{
    int bit = 1 << b;
    if (down == ((g_buttons & bit) != 0)) return;
    int clicks = 1;
    if (down) {
        double t = now_s(), dist = hypot(g_cx - g_last_click_x, g_cy - g_last_click_y);
        /* the second press of a double click: within the double-click time and 4 guest units x k of the first */
        if (b == SP_MB_LEFT && g_last_click_n == 1 && t - g_last_click_t < sp_mac_double_click_ms() / 1000.0 &&
            dist < 12 * gk())
            clicks = 2;
        if (b == SP_MB_LEFT) g_last_click_t = t, g_last_click_x = g_cx, g_last_click_y = g_cy, g_last_click_n = clicks;
        g_buttons |= bit;
    } else {
        g_buttons &= ~bit;
    }
    sp_input_mouse_button(s->h, b, down, (int32_t)floor(g_cx), (int32_t)floor(g_cy), clicks);
}

static double g_wheel_acc;
static void wheel_points(spwin *s, double d)
{
    /* + = away from the user (WM_MOUSEWHEEL); 40 points of scroll or pinch per notch, whole notches only, as the
     * macOS host does for trackpads */
    g_wheel_acc += d * (WHEEL_DELTA / 40.0);
    int32_t notches = (int32_t)(g_wheel_acc / WHEEL_DELTA);
    if (!notches) return;
    g_wheel_acc -= notches * WHEEL_DELTA;
    sp_input_wheel(s->h, notches * WHEEL_DELTA);
}

/* ---- keys ---------------------------------------------------------------------------------------- */
/* USB HID usage (UIKeyboardHIDUsage) -> Mac virtual key code (kVK_*), the code sp_keymap.c maps to Windows. */
static int hid_to_kvk(long u)
{
    static const uint8_t letters[26] = {0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
                                        0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06};
    static const uint8_t digits[10] = {0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D};  /* 1..9, 0 */
    static const uint8_t fkeys[12] = {0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F};
    static const uint8_t kp[10] = {0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C, 0x52};      /* KP1..9, KP0 */
    static const uint8_t fhi[8] = {0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A};                    /* F13..F20 */
    if (u >= 0x04 && u <= 0x1D) return letters[u - 0x04];
    if (u >= 0x1E && u <= 0x27) return digits[u - 0x1E];
    if (u >= 0x3A && u <= 0x45) return fkeys[u - 0x3A];
    if (u >= 0x59 && u <= 0x62) return kp[u - 0x59];
    if (u >= 0x68 && u <= 0x6F) return fhi[u - 0x68];
    switch (u) {
    case 0x28: return 0x24;   /* Return */
    case 0x29: return 0x35;   /* Escape */
    case 0x2A: return 0x33;   /* Backspace (Mac Delete) */
    case 0x2B: return 0x30;   /* Tab */
    case 0x2C: return 0x31;   /* Space */
    case 0x2D: return 0x1B;   /* - */
    case 0x2E: return 0x18;   /* = */
    case 0x2F: return 0x21;   /* [ */
    case 0x30: return 0x1E;   /* ] */
    case 0x31: return 0x2A;   /* \ */
    case 0x32: return 0x2A;   /* non-US # */
    case 0x33: return 0x29;   /* ; */
    case 0x34: return 0x27;   /* ' */
    case 0x35: return 0x32;   /* ` */
    case 0x36: return 0x2B;   /* , */
    case 0x37: return 0x2F;   /* . */
    case 0x38: return 0x2C;   /* / */
    case 0x39: return 0x39;   /* Caps Lock */
    case 0x46: return 0x69;   /* Print Screen (F13 on a Mac keyboard) */
    case 0x47: return 0x6B;   /* Scroll Lock (F14) */
    case 0x48: return 0x71;   /* Pause (F15) */
    case 0x49: return 0x72;   /* Insert (Help) */
    case 0x4A: return 0x73;   /* Home */
    case 0x4B: return 0x74;   /* Page Up */
    case 0x4C: return 0x75;   /* Delete forward */
    case 0x4D: return 0x77;   /* End */
    case 0x4E: return 0x79;   /* Page Down */
    case 0x4F: return 0x7C;   /* Right */
    case 0x50: return 0x7B;   /* Left */
    case 0x51: return 0x7D;   /* Down */
    case 0x52: return 0x7E;   /* Up */
    case 0x53: return 0x47;   /* Num Lock (keypad Clear) */
    case 0x54: return 0x4B;   /* KP / */
    case 0x55: return 0x43;   /* KP * */
    case 0x56: return 0x4E;   /* KP - */
    case 0x57: return 0x45;   /* KP + */
    case 0x58: return 0x4C;   /* KP Enter */
    case 0x63: return 0x41;   /* KP . */
    case 0x64: return 0x0A;   /* non-US \ (ISO section) */
    case 0x67: return 0x51;   /* KP = */
    case 0xE0: return 0x3B;   /* left Control */
    case 0xE1: return 0x38;   /* left Shift */
    case 0xE2: return 0x3A;   /* left Option/Alt */
    case 0xE3: return 0x37;   /* left Command */
    case 0xE4: return 0x3E;   /* right Control */
    case 0xE5: return 0x3C;   /* right Shift */
    case 0xE6: return 0x3D;   /* right Option/Alt */
    case 0xE7: return 0x36;   /* right Command */
    default: return -1;
    }
}

static int is_modifier_kvk(int k) { return k == 0x3B || k == 0x38 || k == 0x3A || k == 0x37 || k == 0x3E || k == 0x3C || k == 0x3D || k == 0x36; }

static int utf16_of(NSString *s, uint16_t *out, int max)
{
    if (!s) return 0;
    NSUInteger n = s.length;
    if (n > (NSUInteger)max) n = (NSUInteger)max;
    [s getCharacters:(unichar *)out range:NSMakeRange(0, n)];
    return (int)n;
}

/* Hardware key auto-repeat (UIKit sends one press per key): the Windows defaults, 500 ms then 30 per second. */
static struct { int kvk; uint16_t ch[8], ig[8]; int n, ni; double next; } g_rep = {.kvk = -1};

static void key_event(int kvk, int action, NSString *chars, NSString *ign)
{
    uint16_t ch[8], ig[8];
    int n = utf16_of(chars, ch, 8), ni = utf16_of(ign, ig, 8);
    sp_input_key((uint16_t)kvk, action, ch, n, ig, ni);
    if (action == SP_KEY_DOWN) {
        g_rep.kvk = kvk;
        memcpy(g_rep.ch, ch, sizeof ch); memcpy(g_rep.ig, ig, sizeof ig);
        g_rep.n = n, g_rep.ni = ni;
        g_rep.next = now_s() + 0.5;
    } else if (action == SP_KEY_UP && g_rep.kvk == kvk) {
        g_rep.kvk = -1;
    }
}

static void key_repeat_tick(void)
{
    if (g_rep.kvk < 0) return;
    double t = now_s();
    if (t < g_rep.next) return;
    g_rep.next = t + 1.0 / 30;
    sp_input_key((uint16_t)g_rep.kvk, SP_KEY_REPEAT, g_rep.ch, g_rep.n, g_rep.ig, g_rep.ni);
}

static void handle_presses(NSSet<UIPress *> *presses, int down)
{
    if (g_test_mode || !first_win()) return;
    for (UIPress *p in presses) {
        UIKey *k = p.key;
        if (!k) continue;
        int kvk = hid_to_kvk((long)k.keyCode);
        if (kvk < 0) continue;
        if (kvk == 0x39) {                               /* Caps Lock: one press toggles, as flagsChanged on macOS */
            if (down) sp_input_capslock((k.modifierFlags & UIKeyModifierAlphaShift) != 0);
            continue;
        }
        if (is_modifier_kvk(kvk)) { sp_input_modifier((uint16_t)kvk, down); continue; }
        if (down && (k.modifierFlags & UIKeyModifierCommand) && kvk == 0x0C) {   /* Cmd-Q */
            spwin *s = input_win();
            if (s) sgp_host_close_request(s->h, "Cmd-Q");
            continue;
        }
        key_event(kvk, down ? SP_KEY_DOWN : SP_KEY_UP, k.characters, k.charactersIgnoringModifiers);
    }
}

/* Software keyboard text: printable ASCII as the US-layout key that types it (WM_KEYDOWN, WM_CHAR, WM_KEYUP, with
 * Shift around it when needed), anything else as text input (WM_CHAR through the text-input core). */
static int ascii_kvk(unichar c, int *shift)
{
    static const char *plain = "asdfhgzxcv\0bqweryt123465=97-80]ou[ip\0lj'k;\\,/nm.\0 `";
    static const char *shifted = "ASDFHGZXCV\0BQWERYT!@#$^%+(&_*)}OU{IP\0LJ\"K:|<?NM>\0 ~";
    *shift = 0;
    for (int i = 0; i < 0x33; i++) {
        if (plain[i] && plain[i] == c) return i;
        if (shifted[i] && shifted[i] == c) { *shift = shifted[i] != plain[i]; return i; }
    }
    return -1;
}

static void type_text(NSString *text)
{
    if (!first_win()) return;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        int shift, kvk;
        if (c == '\n' || c == '\r') kvk = 0x24, shift = 0;
        else if (c == '\t') kvk = 0x30, shift = 0;
        else kvk = c < 0x80 ? ascii_kvk(c, &shift) : -1;
        if (kvk < 0) { uint16_t u = c; sp_ti_insert(&u, 1); continue; }
        NSString *s = [NSString stringWithCharacters:&c length:1];
        unichar lc = shift && c >= 'A' && c <= 'Z' ? (unichar)(c + 32) : c;
        NSString *ign = [NSString stringWithCharacters:&lc length:1];
        if (shift) sp_input_modifier(0x38, 1);
        uint16_t ch[1] = {c}, ig[1] = {lc};
        sp_input_key((uint16_t)kvk, SP_KEY_DOWN, ch, 1, ig, 1);
        sp_input_key((uint16_t)kvk, SP_KEY_UP, ch, 1, ig, 1);
        (void)s; (void)ign;
        if (shift) sp_input_modifier(0x38, 0);
    }
}

static void tap_key(int kvk, unichar c)
{
    if (!first_win()) return;
    uint16_t ch[1] = {c};
    sp_input_key((uint16_t)kvk, SP_KEY_DOWN, ch, c ? 1 : 0, ch, c ? 1 : 0);
    sp_input_key((uint16_t)kvk, SP_KEY_UP, ch, c ? 1 : 0, ch, c ? 1 : 0);
}

/* ---- touches -> mouse ------------------------------------------------------------------------------
 * Gestures (one at a time; a gesture ends when every finger has lifted):
 *   one finger     hover where it lands, then the left button: a tap clicks there, a drag presses where the finger
 *                  landed and moves by the finger's motion (a press starts after SLOP_PT of movement or
 *                  PRESS_DELAY_S of holding still)
 *   two fingers    pan = right-button drag: Spore turns the camera on a right drag [obs: platform-macos.md 10.10,
 *                  scripted right-drags turn the Creature-stage camera], warping the cursor back to the press point
 *                  each frame, which the relative motion follows as a mouse would; pinch = the wheel at the first
 *                  finger's point (camera zoom; over an editor part, its size); tap = a right click between the fingers
 *   three fingers  tap = Esc
 * Mouse output goes through a queue that puts at least one presented frame between a hover and the press after it
 * and between a press and its release: the game reads the cursor once per frame, so a press in the same frame as
 * the move to it would hit what was under the previous point (a part's handles appear only under the cursor). */

enum { G_NONE, G_PENDING, G_LEFT, G_TWO, G_THREE, G_DONE };
enum { M_UNDECIDED, M_PAN, M_PINCH };
static struct {
    int state, mode;
    UITouch *t[3];
    int n;
    double t0;                 /* the gesture's start */
    CGPoint p0;                /* PENDING: where the finger went down (view points) */
    CGPoint prev;              /* LEFT: the finger's previous point; TWO: the previous centroid */
    CGPoint c0;                /* TWO: the start centroid */
    double d0, dprev;          /* TWO: finger distance at the start, previously */
    int btn;                   /* LEFT: the button the one-finger drag holds (left, or right in camera mode) */
} G;

/* Camera mode (the camera button on the screen's other side): one-finger drags hold the right button, which turns
 * the camera in the editors and the stages, as two-finger drags do; taps still click. */
static int g_cam_mode;

#define SLOP_PT 8.0
#define PRESS_DELAY_S 0.3
#define LATE_TWO_S 0.5             /* a second finger this soon after the first still makes a two-finger gesture */
#define TAP_S 0.35
#define PINCH_PT_PER_NOTCH 24.0

/* ---- the output queue ---- */
enum { A_MOVE_ABS, A_MOVE_REL, A_DOWN, A_UP, A_WHEEL, A_KEY };
typedef struct { int kind, b; double x, y; } act;
#define QCAP 64
static act g_q[QCAP];
static int g_qh, g_qn;
static uint64_t g_q_frame;     /* the presented-frame count when the last mouse event went out */
static double g_q_time;

uint64_t mt_ios_frames_presented(void);   /* mt_ios.m (the Metal back end's iOS glue) */
static uint64_t frames_now(void) { return mt_ios_frames_presented(); }

static void q_run(void);

static void q_push(int kind, int b, double x, double y)
{
    if (g_qn) {                                          /* coalesce moves at the tail */
        act *t = &g_q[(g_qh + g_qn - 1) % QCAP];
        if (kind == A_MOVE_REL && t->kind == A_MOVE_REL) { t->x += x, t->y += y; q_run(); return; }
        if (kind == A_MOVE_ABS && (t->kind == A_MOVE_ABS || t->kind == A_MOVE_REL)) { *t = (act){kind, b, x, y}; q_run(); return; }
    }
    if (g_qn == QCAP) { g_qh = (g_qh + 1) % QCAP; g_qn--; }   /* full (the game stopped presenting): drop the oldest */
    g_q[(g_qh + g_qn) % QCAP] = (act){kind, b, x, y};
    g_qn++;
    q_run();
}

static void q_run(void)
{
    spwin *s = input_win();
    if (!s) { g_qn = 0; return; }
    while (g_qn) {
        act *a = &g_q[g_qh];
        if (a->kind == A_DOWN || a->kind == A_UP) {
            /* one presented frame since the previous mouse event (or 50 ms, when the game is not presenting) */
            if (frames_now() == g_q_frame && now_s() - g_q_time < 0.05) break;
        }
        switch (a->kind) {
        case A_MOVE_ABS: g_cursor_scripted = 0; mouse_to(s, a->x, a->y); break;
        case A_MOVE_REL: g_cursor_scripted = 0; mouse_by(s, a->x, a->y); break;
        case A_DOWN:
            if (a->b == SP_MB_LEFT) g_shape_at_press = g_shape;
            button(s, a->b, 1);
            break;
        case A_UP:
            button(s, a->b, 0);
            if (a->b == SP_MB_LEFT) keyboard_after_click();
            break;
        case A_WHEEL: wheel_points(s, a->x); break;
        case A_KEY: tap_key(a->b, (unichar)a->x); break;
        }
        g_qh = (g_qh + 1) % QCAP;
        g_qn--;
        if (a->kind != A_WHEEL && a->kind != A_KEY) g_q_frame = frames_now(), g_q_time = now_s();
    }
}

/* ---- gestures ---- */
static double pt_dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }

static CGPoint touch_pt(UITouch *t) { return [t locationInView:g_view]; }

static void centroid(CGPoint *c, double *d)
{
    CGPoint a = touch_pt(G.t[0]), b = touch_pt(G.t[1]);
    *c = CGPointMake((a.x + b.x) / 2, (a.y + b.y) / 2);
    *d = pt_dist(a, b);
}

/* client units per view point */
static double cl_sx(spwin *s) { return s->content.size.width > 0 ? s->lw / s->content.size.width : gk(); }
static double cl_sy(spwin *s) { return s->content.size.height > 0 ? s->lh / s->content.size.height : gk(); }

static void hover_at(spwin *s, CGPoint p)
{
    double cx, cy;
    view_to_client(s, p, &cx, &cy);
    q_push(A_MOVE_ABS, 0, cx, cy);
}

static void move_by_points(spwin *s, double dx, double dy) { q_push(A_MOVE_REL, 0, dx * cl_sx(s), dy * cl_sy(s)); }

static void press_left(spwin *s)    /* a one-finger drag starts: the left button, or the right in camera mode */
{
    (void)s;
    G.state = G_LEFT;
    G.prev = G.p0;
    G.btn = g_cam_mode ? SP_MB_RIGHT : SP_MB_LEFT;
    q_push(A_DOWN, G.btn, 0, 0);
}

static void touch_tick(void)  /* from the pump: queued output, and a held finger becomes a press */
{
    spwin *s = input_win();
    if (s && G.state == G_PENDING && !g_cam_mode && now_s() - G.t0 >= PRESS_DELAY_S) press_left(s);
    q_run();
}

/* iPad mouse or trackpad: absolute, with the buttons the event reports. */
static int g_ptr_buttons;
static void pointer_buttons(spwin *s, UIEvent *ev, int ending)
{
    (void)s;
    UIEventButtonMask m = ending ? 0 : ev.buttonMask;
    int want = ((m & UIEventButtonMaskPrimary) ? 1 << SP_MB_LEFT : 0) | ((m & UIEventButtonMaskSecondary) ? 1 << SP_MB_RIGHT : 0) |
               ((m & UIEventButtonMaskForButtonNumber(3)) ? 1 << SP_MB_MIDDLE : 0);
    for (int b = 0; b < 3; b++)
        if ((want ^ g_ptr_buttons) & (1 << b)) q_push(want & (1 << b) ? A_DOWN : A_UP, b, 0, 0);
    g_ptr_buttons = want;
}

static int is_pointer(UITouch *t) { return t.type == UITouchTypeIndirectPointer; }

static void touches_began(NSSet<UITouch *> *ts, UIEvent *ev)
{
    spwin *s = input_win();
    if (!s || g_test_mode) return;
    for (UITouch *t in ts) {
        if (is_pointer(t)) {
            hover_at(s, touch_pt(t));
            pointer_buttons(s, ev, 0);
            continue;
        }
        if (G.n < 3) G.t[G.n++] = t;
        else continue;
        if (G.n == 1 && G.state == G_NONE) {
            G.state = G_PENDING;
            G.t0 = now_s();
            G.p0 = touch_pt(t);
            hover_at(s, G.p0);                   /* hover first: the UI under the finger reacts as to a mouse */
        } else if (G.n == 2 && G.state == G_LEFT && now_s() - G.t0 < LATE_TWO_S &&
                   pt_dist(touch_pt(G.t[0]), G.p0) < 2 * SLOP_PT) {
            /* the second finger came a little late, after the first one's hold had pressed the button: let the
             * button go (a click where the finger rests) and make it the two-finger gesture that was meant */
            q_push(A_UP, G.btn, 0, 0);
            G.state = G_PENDING;
        }
        if (G.n == 2 && G.state == G_PENDING) {
            G.state = G_TWO;
            G.mode = M_UNDECIDED;
            G.t0 = now_s();
            centroid(&G.c0, &G.d0);
            G.prev = G.c0;
            G.dprev = G.d0;
        } else if (G.n == 3 && G.state == G_TWO) {
            if (G.mode == M_PAN) q_push(A_UP, SP_MB_RIGHT, 0, 0);
            G.state = G.mode == M_UNDECIDED ? G_THREE : G_DONE;
        }
    }
}

static void touches_moved(NSSet<UITouch *> *ts, UIEvent *ev)
{
    spwin *s = input_win();
    if (!s || g_test_mode) return;
    for (UITouch *t in ts)
        if (is_pointer(t)) { hover_at(s, touch_pt(t)); pointer_buttons(s, ev, 0); }
    if (G.state == G_PENDING && pt_dist(touch_pt(G.t[0]), G.p0) > SLOP_PT) press_left(s);
    if (G.state == G_LEFT && [ts containsObject:G.t[0]]) {
        CGPoint p = touch_pt(G.t[0]);
        move_by_points(s, p.x - G.prev.x, p.y - G.prev.y);
        G.prev = p;
    } else if (G.state == G_TWO && G.n >= 2) {
        CGPoint c;
        double d;
        centroid(&c, &d);
        if (G.mode == M_UNDECIDED) {
            if (fabs(d - G.d0) > 1.5 * SLOP_PT) G.mode = M_PINCH, G.dprev = d;
            else if (pt_dist(c, G.c0) > 1.5 * SLOP_PT) {
                G.mode = M_PAN;
                G.prev = c;
                q_push(A_DOWN, SP_MB_RIGHT, 0, 0);    /* at the cursor: where the first finger landed */
            }
        } else if (G.mode == M_PAN) {
            move_by_points(s, c.x - G.prev.x, c.y - G.prev.y);
            G.prev = c;
        } else {
            /* fingers apart = wheel away from the user = zoom in (Spore) */
            q_push(A_WHEEL, 0, (d - G.dprev) * (40.0 / PINCH_PT_PER_NOTCH), 0);
            G.dprev = d;
        }
    }
}

static void touches_finished(NSSet<UITouch *> *ts, UIEvent *ev, int cancelled)
{
    spwin *s = input_win();
    if (!s || g_test_mode) { memset(&G, 0, sizeof G); return; }
    for (UITouch *t in ts) {
        if (is_pointer(t)) { pointer_buttons(s, ev, 1); continue; }
        int i;
        for (i = 0; i < G.n && G.t[i] != t; i++) {}
        if (i == G.n) continue;
        double dt = now_s() - G.t0;
        switch (G.state) {
        case G_PENDING:                                  /* a tap: click where the finger was (not when iOS took it) */
            if (!cancelled) { q_push(A_DOWN, SP_MB_LEFT, 0, 0); q_push(A_UP, SP_MB_LEFT, 0, 0); }
            G.state = G_DONE;
            break;
        case G_LEFT:
            if (i == 0) { q_push(A_UP, G.btn, 0, 0); G.state = G_DONE; }
            break;
        case G_TWO:
            if (G.mode == M_PAN) q_push(A_UP, SP_MB_RIGHT, 0, 0);
            else if (G.mode == M_UNDECIDED && dt < TAP_S && !cancelled) {   /* a two-finger tap: right click */
                CGPoint c; double d;
                centroid(&c, &d);
                hover_at(s, c);
                q_push(A_DOWN, SP_MB_RIGHT, 0, 0);
                q_push(A_UP, SP_MB_RIGHT, 0, 0);
            }
            G.state = G_DONE;
            break;
        case G_THREE:
            if (dt < TAP_S && !cancelled) q_push(A_KEY, 0x35, 0x1B, 0);   /* a three-finger tap: Esc */
            G.state = G_DONE;
            break;
        default: break;
        }
        for (int k = i; k < G.n - 1; k++) G.t[k] = G.t[k + 1];
        G.t[--G.n] = nil;
    }
    if (G.n == 0) G.state = G_NONE, G.mode = M_UNDECIDED;
}
static void touches_ended(NSSet<UITouch *> *ts, UIEvent *ev) { touches_finished(ts, ev, 0); }
static void touches_cancelled(NSSet<UITouch *> *ts, UIEvent *ev) { touches_finished(ts, ev, 1); }

/* ---- views ---------------------------------------------------------------------------------------- */
@implementation SPView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (CAMetalLayer *)metalLayer { return (CAMetalLayer *)self.layer; }
- (instancetype)initWithFrame:(CGRect)f
{
    if ((self = [super initWithFrame:f])) {
        CAMetalLayer *l = self.metalLayer;
        l.device = g_dev;
        l.pixelFormat = MTLPixelFormatBGRA8Unorm;
        l.framebufferOnly = YES;
        l.opaque = YES;
        self.multipleTouchEnabled = YES;
        self.backgroundColor = UIColor.blackColor;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIHoverGestureRecognizer *hv = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)];
        [self addGestureRecognizer:hv];
        UIPanGestureRecognizer *sc = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scroll:)];
        sc.allowedScrollTypesMask = UIScrollTypeMaskAll;
        sc.allowedTouchTypes = @[];                     /* scroll-wheel and trackpad scrolls only, no fingers */
        [self addGestureRecognizer:sc];
    }
    return self;
}
- (void)updateDrawableSize
{
    /* the drawable is the panel's own pixels: the game's frame is scaled to them once, by the present pass's sharp
     * filter (mt_present.mm), and Core Animation shows the drawable 1:1 instead of scaling it again */
    double k = self.window.screen.nativeScale > 0 ? self.window.screen.nativeScale : UIScreen.mainScreen.nativeScale;
    CAMetalLayer *l = self.metalLayer;
    l.contentsScale = k;
    l.drawableSize = CGSizeMake(round(self.bounds.size.width * k), round(self.bounds.size.height * k));
}
- (void)layoutSubviews
{
    [super layoutSubviews];
    [self updateDrawableSize];
    int32_t sw, sh;
    screen_size_guest(&sw, &sh);
    for (int i = 0; i < MAXW; i++)
        if (g_w[i].h) { report_rect(&g_w[i]); sp_window_display_change(g_w[i].h, 32, sw, sh); }
}
- (void)safeAreaInsetsDidChange { [super safeAreaInsetsDidChange]; [self setNeedsLayout]; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { touches_began(t, e); }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { touches_moved(t, e); }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { touches_ended(t, e); }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { touches_cancelled(t, e); }
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 1); }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 0); }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 0); }
- (void)hover:(UIHoverGestureRecognizer *)g
{
    spwin *s = input_win();
    if (!s || g_test_mode) return;
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged)
        hover_at(s, [g locationInView:self]);
    else if (g.state == UIGestureRecognizerStateEnded) sp_input_mouse_exited(s->h);
}
- (void)scroll:(UIPanGestureRecognizer *)g
{
    spwin *s = input_win();
    if (!s || g_test_mode) return;
    CGPoint t = [g translationInView:self];
    [g setTranslation:CGPointZero inView:self];
    q_push(A_WHEEL, 0, t.y, 0);
}
@end

@implementation SPTextProxy
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }                       /* so Backspace always reaches deleteBackward */
- (void)insertText:(NSString *)text
{
    type_text(text);
    if (kb_auto() && [text isEqualToString:@"\n"]) keyboard_show(0);   /* Return ends the entry */
}
- (void)deleteBackward { tap_key(0x33, 0x08); }
/* a hardware keyboard while the software keyboard is up: the same path as without it */
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 1); }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 0); }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { handle_presses(p, 0); }
@end

@implementation SPRootController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (void)escTapped { tap_key(0x35, 0x1B); }
- (void)keyboardTapped { keyboard_show(!g_text.isFirstResponder); }
- (void)cameraTapped:(UIButton *)b
{
    g_cam_mode = !g_cam_mode;
    b.selected = g_cam_mode;
    b.backgroundColor = g_cam_mode ? [UIColor colorWithRed:0.2 green:0.5 blue:1 alpha:0.8] : [UIColor colorWithWhite:0.15 alpha:0.55];
}
/* The wheel buttons: one notch on the press, then repeating while held. The notch goes to the cursor, which stays
 * where the last finger lifted: tap a part (a spine vertebra), then + / - to scale it; over empty space they zoom. */
- (void)wheelStep { q_push(A_WHEEL, 0, self.wheelDir * 40.0, 0); }
- (void)wheelDown:(UIButton *)b
{
    self.wheelDir = b.tag;
    [self wheelStep];
    [self.wheelTimer invalidate];
    self.wheelTimer = [NSTimer scheduledTimerWithTimeInterval:0.4 repeats:NO block:^(NSTimer *t) {
        (void)t;
        self.wheelTimer = [NSTimer scheduledTimerWithTimeInterval:0.12 target:self selector:@selector(wheelStep)
                                                        userInfo:nil repeats:YES];
    }];
}
- (void)wheelUp:(UIButton *)b { (void)b; [self.wheelTimer invalidate]; self.wheelTimer = nil; }
- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    if (!g_overlay || !g_view) return;
    /* Esc and the keyboard in the strip on the Dynamic Island's side, below the island (which sits in the middle of
     * that side in landscape, about 126 points tall); the camera and wheel buttons in the strip on the other side,
     * centred. With no strips (an iPad) they go over the game's bottom corners. */
    CGRect a = screen_rect_pt(), v = self.view.bounds;
    CGFloat w = 44, H = v.size.height, gap = 8;
    CGFloat h1 = w * 2 + gap, h2 = w * 3 + gap * 2;
    CGFloat left = a.origin.x, right = v.size.width - CGRectGetMaxX(a);
    int island_right = island_side() > 0;
    CGFloat isl = island_right ? right : left, other = island_right ? left : right;
    CGFloat isl_x = island_right ? CGRectGetMaxX(a) : 0, other_x = island_right ? 0 : CGRectGetMaxX(a);
    if (isl >= w + 4) g_overlay.frame = CGRectMake(isl_x + (isl - w) / 2, fmin(H / 2 + 75, H - h1 - 12), w, h1);
    else g_overlay.frame = CGRectMake(island_right ? CGRectGetMaxX(a) - w - 8 : a.origin.x + 8, H - h1 - 12, w, h1);
    if (other >= w + 4) g_tools.frame = CGRectMake(other_x + (other - w) / 2, (H - h2) / 2, w, h2);
    else g_tools.frame = CGRectMake(island_right ? a.origin.x + 8 : CGRectGetMaxX(a) - w - 8, H - h2 - 12, w, h2);
}
@end

static UIButton *make_button(NSString *symbol, SEL action)
{
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    b.tintColor = [UIColor colorWithWhite:1 alpha:0.75];
    b.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.55];
    b.layer.cornerRadius = 10;
    if (action) [b addTarget:g_root action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

/* Called by the app's scene delegate (ios/app/main.m) with the connected UIWindowScene: the window, the game
 * view and the on-screen buttons. */
void sp_ios_scene_connect(void *window_scene)
{
    UIWindowScene *sc = (__bridge UIWindowScene *)window_scene;
    if (!g_dev) g_dev = MTLCreateSystemDefaultDevice();
    g_window = [[UIWindow alloc] initWithWindowScene:sc];
    g_root = [SPRootController new];
    g_window.rootViewController = g_root;
    g_view = [[SPView alloc] initWithFrame:g_root.view.bounds];
    [g_root.view addSubview:g_view];
    g_text = [[SPTextProxy alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
    g_text.autocorrectionType = UITextAutocorrectionTypeNo;
    g_text.autocapitalizationType = UITextAutocapitalizationTypeNone;
    g_text.spellCheckingType = UITextSpellCheckingTypeNo;
    g_text.smartQuotesType = UITextSmartQuotesTypeNo;
    g_text.smartDashesType = UITextSmartDashesTypeNo;
    g_text.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    g_text.keyboardType = UIKeyboardTypeASCIICapable;
    g_text.returnKeyType = UIReturnKeyDone;
    [g_view addSubview:g_text];
    g_overlay = [[UIStackView alloc] initWithArrangedSubviews:@[
        make_button(@"escape", @selector(escTapped)), make_button(@"keyboard", @selector(keyboardTapped))
    ]];
    g_overlay.axis = UILayoutConstraintAxisVertical;
    g_overlay.spacing = 8;
    g_overlay.distribution = UIStackViewDistributionFillEqually;
    const char *hb = getenv("SPORE_IOS_BUTTONS");
    g_overlay.hidden = hb && *hb == '0';
    [g_root.view addSubview:g_overlay];
    UIButton *cam = make_button(@"rotate.3d", @selector(cameraTapped:));
    UIButton *plus = make_button(@"plus", NULL), *minus = make_button(@"minus", NULL);
    plus.tag = 1, minus.tag = -1;
    for (UIButton *b in @[plus, minus]) {
        [b addTarget:g_root action:@selector(wheelDown:) forControlEvents:UIControlEventTouchDown];
        [b addTarget:g_root action:@selector(wheelUp:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    }
    g_tools = [[UIStackView alloc] initWithArrangedSubviews:@[cam, plus, minus]];
    g_tools.axis = UILayoutConstraintAxisVertical;
    g_tools.spacing = 8;
    g_tools.distribution = UIStackViewDistributionFillEqually;
    g_tools.hidden = g_overlay.hidden;
    [g_root.view addSubview:g_tools];
    [g_window makeKeyAndVisible];
    [g_view becomeFirstResponder];
    [g_view updateDrawableSize];
}

UIView *sp_ios_game_view(void) { return g_view; }

/* The scene's orientation changed (ios/app/main.m): a turn from one landscape side to the other keeps the size, so
 * UIKit lays nothing out by itself, but the island changed sides and the game's area with it. */
void sp_ios_relayout(void)
{
    [g_view setNeedsLayout];
    [g_root.view setNeedsLayout];
}

/* The screen's aspect at each Interface Size below the native one, for the game's resolution list (runtime/d3d9null
 * d3d9_adapter.c, which adds them to its standard sizes up to the guest screen, sorted). */
unsigned sg_host_extra_modes(uint32_t out[][2], unsigned cap)
{
    static NSString *const sizes[] = {@"large", @"medium", @"small"};
    CGRect a = screen_rect_pt();
    unsigned n = 0;
    for (unsigned i = 0; i < sizeof sizes / sizeof sizes[0] && n < cap; i++) {
        double k = ui_scale_for(sizes[i]);
        out[n][0] = (uint32_t)lround(a.size.width * k);
        out[n][1] = (uint32_t)lround(a.size.height * k);
        n++;
    }
    return n;
}

/* The game's screen area in panel pixels, for the renderer's automatic render scale (SPORE_RENDER_SCALE=auto,
 * runtime/d3d9metal mt_d3d9.mm choose_render_scale): a low resolution with a large UI is drawn at the whole
 * multiple nearest to the panel. */
int sg_host_native_pixels(uint32_t *w, uint32_t *h)
{
    CGRect a = screen_rect_pt();
    double n = native_scale();
    if (a.size.width < 1 || a.size.height < 1) return -1;
    *w = (uint32_t)lround(a.size.width * n);
    *h = (uint32_t)lround(a.size.height * n);
    return 0;
}

unsigned d3d9_adapter_mode_list(uint32_t out[][2]);

/* The Interface Size's resolution as an index into the game's resolution list, for its resolution option
 * (Preferences.prop OptionScreenSize). The list [obs: docs/design/platform-macos.md 11.6, the settings code
 * 0x7ccf00] holds the adapter's X8R8G8B8 modes (d3d9_adapter_mode_list) that are at least the minimum, 800x600, and
 * at most the desktop. An index past the end makes the game fall back to 800x600 windowed [obs: on the iPhone 17,
 * index 6 of 6 entries]. -1 when the size is not in the list. */
int sp_ios_default_mode(uint32_t *w_out, uint32_t *h_out)
{
    uint32_t m[64][2];
    CGRect a = screen_rect_pt();
    double k = ui_scale();
    uint32_t w = (uint32_t)lround(a.size.width * k), h = (uint32_t)lround(a.size.height * k);
    unsigned n = d3d9_adapter_mode_list(m);
    int at = -1, i = 0;
    for (unsigned j = 0; j < n; j++) {
        if (m[j][0] < 800 || m[j][1] < 600) continue;   /* below the game's minimum: not in its list */
        if (m[j][0] == w && m[j][1] == h) at = i;
        i++;
    }
    if (w_out) *w_out = w;
    if (h_out) *h_out = h;
    return at;
}

/* Scene lifecycle, from the scene delegate: the game is told it is inactive (WM_ACTIVATEAPP 0) when the scene
 * resigns active, and the pump holds the game thread while the app is in the background (sp_ios_scene_background),
 * so no GPU work is submitted there (iOS does not allow it). */
void sp_ios_scene_active(int active)
{
    g_foreground = active;
    spwin *s = first_win();
    if (!active) {
        g_rep.kvk = -1;
        if (s && g_activated) {
            g_activated = 0;
            sp_release_capture();
            stall_suspend(1);
            sp_input_reset();
            sp_window_activate(s->h, 0, 1);
        }
    } else if (s && !g_activated && !g_test_mode) {
        g_activated = 1;
        stall_suspend(0);
        sp_window_activate(s->h, 1, 1);
    }
}

void sp_ios_scene_background(int bg) { g_background = bg; }

void sp_ios_audio_pause(int on);
__attribute__((weak)) void sp_ios_audio_pause(int on) { (void)on; }

/* ---- the pump ---------------------------------------------------------------------------------- */
static void drain(void *c)
{
    (void)c;
    @autoreleasepool {
        /* every UIKit event waiting (touches, keys, lifecycle); the handlers translate them */
        while (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, TRUE) == kCFRunLoopRunHandledSource) {}
        /* in the background: hold the game here (no GPU work is allowed there) and its sound, until it is back */
        if (g_background) {
            fprintf(stderr, "platform: in the background; the game waits\n");
            sp_ios_audio_pause(1);
            while (g_background) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, TRUE);
            sp_ios_audio_pause(0);
            fprintf(stderr, "platform: back in the foreground\n");
        }
    }
    if (g_pending_activate && g_foreground && !g_test_mode) {
        g_pending_activate = 0;
        spwin *s = first_win();
        if (s && !g_activated) {
            g_activated = 1;
            stall_suspend(0);
            sp_window_activate(s->h, 1, 1);
        }
    }
    touch_tick();
    key_repeat_tick();
}

/* ---- public API -------------------------------------------------------------------------------- */
int sp_mac_app_init(int activate)
{
    (void)activate;
    if (!g_dev) g_dev = MTLCreateSystemDefaultDevice();
    sp_host_hooks hk = {0};
    hk.pump_events = drain; hk.wake = hk_wake;
    hk.client_to_screen = hk_c2s; hk.screen_to_client = hk_s2c; hk.get_client_size = hk_size;
    hk.destroy_window = hk_destroy;
    sp_platform_init(&hk, NULL);
    if (!g_view) fprintf(stderr, "platform: no game view (sp_ios_scene_connect was not called)\n");
    return g_dev && g_view ? 0 : -1;
}

int sp_mac_attach_window(sp_hwnd hw, const char *title, int32_t x, int32_t y, int32_t w, int32_t h)
{
    (void)title; (void)x; (void)y;
    int slot = -1;
    if (by_hwnd(hw)) return 1;
    for (int i = 0; i < MAXW; i++) if (!g_w[i].h) { slot = i; break; }
    if (slot < 0 || !g_view) return 0;
    g_w[slot] = (spwin){hw, 0, w > 0 ? w : 1, h > 0 ? h : 1, CGRectZero};
    if (!g_view.hwnd || !by_hwnd(g_view.hwnd)) g_view.hwnd = hw;
    report_rect(&g_w[slot]);
    spwin *s = &g_w[slot];
    g_cx = s->lw / 2.0, g_cy = s->lh / 2.0;
    fprintf(stderr, "platform: window 0x%x shown in the iOS view, client %dx%d, guest scale %.2f\n", (unsigned)hw, (int)s->lw,
            (int)s->lh, gk());
    return 1;
}

void sp_mac_detach_window(sp_hwnd h) { hk_destroy(NULL, h); }
int32_t sp_mac_caption_height(void) { return 0; }   /* no title bar */

sp_hwnd sp_mac_create_window(const char *title, int32_t x, int32_t y, int32_t w, int32_t h, sp_wndproc_fn proc, void *user,
                             uint32_t style)
{
    sp_hwnd hw = sp_window_register(proc, user, style);
    if (!hw) return 0;
    if (!sp_mac_attach_window(hw, title, x, y, w, h)) { sp_window_unregister(hw); return 0; }
    return hw;
}

void *sp_mac_metal_layer(sp_hwnd h)
{
    spwin *s = by_hwnd(h);
    return s && g_view.hwnd == h ? (__bridge void *)g_view.metalLayer : NULL;
}
int sp_mac_window_number(sp_hwnd h) { for (int i = 0; i < MAXW; i++) if (g_w[i].h == h && h) return i + 1; return 0; }
double sp_mac_backing_scale(sp_hwnd h) { (void)h; return gk(); }
void sp_mac_order_front(sp_hwnd h) { (void)h; }
void sp_mac_set_test_mode(int on) { g_test_mode = on; }

void sp_mac_set_client_size(sp_hwnd h, int32_t w, int32_t hh) { sp_mac_set_client_rect(h, INT32_MIN, INT32_MIN, w, hh); }

void sp_mac_present_clear(sp_hwnd h, float r, float g, float b)
{
    if (!by_hwnd(h) || !g_dev) return;
    static id<MTLCommandQueue> q;
    if (!q) q = [g_dev newCommandQueue];
    @autoreleasepool {
        id<CAMetalDrawable> d = [g_view.metalLayer nextDrawable];
        if (!d) return;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, 1.0);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        [cb presentDrawable:d];
        [cb commit];
    }
}

void sp_mac_wait_message(uint32_t timeout_ms)
{
    if (sp_queue_depth(0) || sp_queue_depth(1)) return;
    atomic_store(&g_waiting, 1);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, timeout_ms / 1000.0, TRUE);
    atomic_store(&g_waiting, 0);
    drain(NULL);
}

/* SetCursorPos moves the virtual cursor (guest screen = client coordinates here). */
int sp_mac_set_cursor_pos(int32_t x, int32_t y)
{
    spwin *s = input_win();
    if (!s) return 0;
    g_cx = x, g_cy = y;
    clamp_cursor(s);
    return 1;
}

int sp_mac_show_cursor(int show)
{
    g_cursor_count += show ? 1 : -1;   /* ShowCursor's display counter; there is no pointer to hide on a touch screen */
    return g_cursor_count;
}

void sp_mac_cursor_release(void) {}
int sp_mac_is_active(void) { return g_activated; }

void sp_mac_set_client_rect(sp_hwnd h, int32_t x, int32_t y, int32_t w, int32_t hh)
{
    (void)x; (void)y;
    spwin *s = by_hwnd(h); if (!s) return;
    s->lw = w < 1 ? 1 : w;
    s->lh = hh < 1 ? 1 : hh;
    report_rect(s);
    clamp_cursor(s);
}

int sp_mac_set_fullscreen(sp_hwnd h, int on)
{
    spwin *s = by_hwnd(h);
    if (!s) return 0;
    s->fs = on ? 1 : 0;   /* windowed and fullscreen are shown the same way: the client fitted into the screen */
    report_rect(s);
    fprintf(stderr, "platform: window 0x%x %s, client %dx%d shown in %.0fx%.0f pt\n", (unsigned)h,
            on ? "fullscreen" : "windowed", (int)s->lw, (int)s->lh, s->content.size.width, s->content.size.height);
    return 1;
}
int sp_mac_is_fullscreen(sp_hwnd h) { spwin *s = by_hwnd(h); return s ? s->fs : 0; }
void sp_mac_set_letterbox(int on) { g_letterbox = on ? 1 : 0; }
void sp_mac_content_rect(sp_hwnd h, double out[4])
{
    spwin *s = by_hwnd(h);
    CGRect r = s ? s->content : CGRectZero;
    out[0] = r.origin.x, out[1] = r.origin.y, out[2] = r.size.width, out[3] = r.size.height;
}
double sp_mac_guest_scale(void) { return gk(); }

void sp_mac_order_out(sp_hwnd h) { (void)h; }
void sp_mac_make_key(sp_hwnd h)
{
    if (!by_hwnd(h)) return;
    if (g_view.hwnd != h) g_view.hwnd = h;
    g_pending_activate = 1;              /* the activation messages follow from the pump, as on macOS */
}
void sp_mac_set_title(sp_hwnd h, const char *utf8) { (void)h; (void)utf8; }
int sp_mac_is_miniaturized(sp_hwnd h) { (void)h; return g_background; }

int sp_mac_screen_safe_area(double out[4])
{
    UIEdgeInsets in = g_view ? g_view.safeAreaInsets : UIEdgeInsetsZero;
    if (out) out[0] = in.top, out[1] = in.bottom, out[2] = in.left, out[3] = in.right;
    return safe_mode() && (in.left > 0 || in.right > 0);
}

void sp_mac_screen_info(int32_t *w, int32_t *h, sp_rect *work, int32_t *hz, int32_t *mm_w, int32_t *mm_h)
{
    int32_t sw, sh;
    screen_size_guest(&sw, &sh);
    if (w) *w = sw;
    if (h) *h = sh;
    if (work) work->left = 0, work->top = 0, work->right = sw, work->bottom = sh;
    /* the panel's rate: 120 on ProMotion iPhones and iPads (the app opts in with CADisableMinimumFrameDurationOnPhone),
     * 60 elsewhere; presents follow the display's refresh, as with vsync on macOS */
    if (hz) {
        NSInteger f = UIScreen.mainScreen.maximumFramesPerSecond;
        *hz = (int32_t)(f > 0 ? f : 60);
    }
    /* physical size at about 160 points per inch (iPhone and iPad mini panels); the game uses the ratio (square
     * pixels) */
    CGRect r = screen_rect_pt();
    if (mm_w) *mm_w = (int32_t)lround(r.size.width * 25.4 / 160.0);
    if (mm_h) *mm_h = (int32_t)lround(r.size.height * 25.4 / 160.0);
}

/* ---- scripted input (SPORE_INPUT_SCRIPT, runtime/platform/guest/src/sgp_run.c) ------------------------------ */
void sp_mac_note_synthetic_point(double ts, double wx, double wy) { (void)ts; (void)wx; (void)wy; }

int sp_mac_post_mouse(sp_hwnd h, int kind, int button_, int32_t x, int32_t y, int clicks)
{
    spwin *s = by_hwnd(h);
    if (!s || button_ < 0 || button_ > 2) return 0;
    g_cursor_scripted = 1;
    g_cx = x, g_cy = y;
    if (kind == 0) { sp_input_mouse_move(h, x, y); return 1; }
    int bit = 1 << button_;
    if (kind == 1) g_buttons |= bit; else g_buttons &= ~bit;
    sp_input_mouse_button(h, button_, kind == 1, x, y, clicks);
    return 1;
}

int sp_mac_post_key(sp_hwnd h, int kind, uint16_t kvk, uint16_t ch)
{
    if (!by_hwnd(h) || (kind != 1 && kind != 2)) return 0;
    sp_input_key(kvk, kind == 1 ? SP_KEY_DOWN : SP_KEY_UP, &ch, ch ? 1 : 0, &ch, ch ? 1 : 0);
    return 1;
}

int sp_mac_post_wheel(sp_hwnd h, int32_t x, int32_t y, int notches)
{
    (void)x; (void)y;
    if (!by_hwnd(h) || !notches) return 0;
    sp_input_wheel(h, notches * WHEEL_DELTA);
    return 1;
}

void sp_mac_cursor_pos(int32_t *x, int32_t *y)
{
    *x = (int32_t)floor(g_cx);
    *y = (int32_t)floor(g_cy);
}

/* The game's cursor shape (SetCursor through runtime/win32). No cursor is drawn on a touch screen; the I-beam
 * (IDC_IBEAM, 32513) tells where a text field is, which opens the software keyboard (keyboard_after_click). */
void sp_mac_set_cursor_shape(uint32_t idc)
{
    if (!idc || idc == g_shape) return;
    if (kb_auto() >= 0 && g_kb_trace) fprintf(stderr, "sp_ios: cursor shape %u -> %u\n", g_shape, idc);
    g_shape = idc;
}

uint32_t sp_mac_clip_get(uint16_t *buf, uint32_t cap)
{
    @autoreleasepool {
        NSString *s = UIPasteboard.generalPasteboard.string;
        if (!s || !cap) return 0;
        NSUInteger n = s.length < cap - 1 ? s.length : cap - 1;
        [s getCharacters:(unichar *)buf range:NSMakeRange(0, n)];
        buf[n] = 0;
        return (uint32_t)n;
    }
}

int sp_mac_clip_set(const uint16_t *u, uint32_t n)
{
    @autoreleasepool {
        UIPasteboard.generalPasteboard.string = [NSString stringWithCharacters:(const unichar *)u length:n];
        return 1;
    }
}

/* MessageBox: an alert over the game, the main run loop spun until it is answered (main thread only). */
int sp_mac_message_box(const char *text, const char *caption, uint32_t type)
{
    if (![NSThread isMainThread] || !g_root) return (type & 0xf) == 4 ? 7 /* IDNO */ : 1 /* IDOK */;
    __block int result = 0;
    @autoreleasepool {
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:[NSString stringWithUTF8String:caption ? caption : ""] ?: @""
                             message:[NSString stringWithUTF8String:text ? text : ""] ?: @""
                      preferredStyle:UIAlertControllerStyleAlert];
        switch (type & 0xf) {
        case 1:
            [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { result = 1; }]];
            [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { result = 2; }]];
            break;
        case 4:
            [a addAction:[UIAlertAction actionWithTitle:@"Yes" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { result = 6; }]];
            [a addAction:[UIAlertAction actionWithTitle:@"No" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { result = 7; }]];
            break;
        default:
            [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { result = 1; }]];
            break;
        }
        [g_root presentViewController:a animated:YES completion:nil];
    }
    while (!result) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, TRUE);
    return result;
}

uint32_t sp_mac_double_click_ms(void) { return 500; }   /* the Windows default */

int sp_mac_snapshot(sp_hwnd h, const char *path)
{
    (void)h; (void)path;
    return 0;   /* the window server picture of macOS has no iOS counterpart for a CAMetalLayer */
}
