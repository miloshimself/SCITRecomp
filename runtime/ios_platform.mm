#ifdef __APPLE__
#include <TargetConditionals.h>
#endif

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS

#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalDisplayLink.h>
#import <GameController/GameController.h>
#import <AVFoundation/AVFoundation.h>
#include "ios_platform.hpp"
#include <mach/mach_time.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <pthread.h>

extern void d3d9_get_ui_metrics(uint32_t& out_ui_w, uint32_t& out_ui_h, float& out_sx, float& out_sy);
extern bool g_d3d9_device_created;
extern int  g_win_width;
extern int  g_win_height;

// ============================================================================
// Shared Thread-Safe iOS State
// ============================================================================

static CAMetalLayer* g_ios_metal_layer = nil;
static std::atomic<bool> g_ios_metal_configured{false};
static std::atomic<bool> g_ios_backgrounded{false};
static std::atomic<int>  g_ios_view_pts_w{844};
static std::atomic<int>  g_ios_view_pts_h{390};
static std::atomic<float> g_ios_screen_scale{2.0f};
static std::atomic<uint32_t> g_ios_screen_px_w{1688};
static std::atomic<uint32_t> g_ios_screen_px_h{780};
static std::atomic<uint32_t> g_ios_refresh_hz{60};
static std::atomic<uint32_t> g_ios_live_dl_hz{0};

// CAMetalDisplayLink -> SCITGameMain drawable handoff (binds ProMotion 120Hz directly to CAMetalLayer)
static std::mutex g_ios_drawable_mtx;
static std::condition_variable g_ios_drawable_cv;
static id<CAMetalDrawable> g_ios_pending_drawable = nil;
static std::atomic<bool> g_ios_using_metal_dl{false};
static double g_ios_prev_dl_ts = 0.0;

// Lock-free monotonic game-clock pause accounting (freezes mach_absolute_time while inactive/backgrounded)
static std::atomic<bool>     g_ios_clock_paused{false};
static std::atomic<uint64_t> g_ios_clock_pause_start{0};
static std::atomic<uint64_t> g_ios_clock_paused_total{0};

static void ios_clock_set_paused(bool paused) {
    bool was = g_ios_clock_paused.load(std::memory_order_acquire);
    if (paused && !was) {
        g_ios_clock_pause_start.store(mach_absolute_time(), std::memory_order_release);
        g_ios_clock_paused.store(true, std::memory_order_release);
    } else if (!paused && was) {
        uint64_t now = mach_absolute_time();
        uint64_t start = g_ios_clock_pause_start.load(std::memory_order_acquire);
        if (now > start) {
            g_ios_clock_paused_total.fetch_add(now - start, std::memory_order_acq_rel);
        }
        g_ios_clock_paused.store(false, std::memory_order_release);
    }
}

uint64_t ios_get_monotonic_mach_ticks() {
    uint64_t paused_tot = g_ios_clock_paused_total.load(std::memory_order_acquire);
    uint64_t t = g_ios_clock_paused.load(std::memory_order_acquire)
                     ? g_ios_clock_pause_start.load(std::memory_order_acquire)
                     : mach_absolute_time();
    return (t > paused_tot) ? (t - paused_tot) : 0ull;
}

void ios_boost_game_thread_qos() {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

int ios_get_thermal_state() {
    return (int)[NSProcessInfo processInfo].thermalState;
}

static std::mutex g_ios_input_mtx;
static std::deque<IosTouchEvent> g_ios_win_msgs;
static uint8_t  g_ios_dik_keys[256] = {};
static int32_t  g_ios_mouse_dx = 0;
static int32_t  g_ios_mouse_dy = 0;
static uint8_t  g_ios_mouse_btns[4] = {};
static std::atomic<int> g_ios_cursor_x{0};
static std::atomic<int> g_ios_cursor_y{0};

// Touch-to-PC-mouse state machine:
// The game's UI ignores mouse clicks while in Gamepad mode (which activates whenever stick/jump/pause
// is used) until abs(mouseDX) > 8 || abs(mouseDY) > 8, and expects hover before MOUSE_DOWN.
// Sending 2 frames of dy=24 hover (zero horizontal camera twitch) + guaranteed >=1 frame MOUSE_DOWN
// ensures every tap registers on the very first touch, even on quick taps or preselected menus.
enum IosTouchMousePhase : int {
    TM_IDLE = 0,
    TM_HOVER_1 = 1,
    TM_HOVER_2 = 2,
    TM_DOWN_PENDING = 3,
    TM_HELD = 4,
};
static IosTouchMousePhase g_tm_phase = TM_IDLE;
static bool g_tm_finger_down = false;

// Virtual touch-pad state (merged with physical GCController)
static float    g_vstick_x = 0.0f; // -1..+1
static float    g_vstick_y = 0.0f; // -1..+1 (+1 = UP)
static bool     g_vbtn_jump = false;
static bool     g_vbtn_pause = false;
static bool     g_vbtn_action = false;
static GCController* g_ios_controller = nil;

static int g_saved_argc = 0;
static char** g_saved_argv = nullptr;

static void scale_touch_to_guest(CGPoint pt, int& gx, int& gy) {
    int vw = g_ios_view_pts_w.load(std::memory_order_relaxed);
    int vh = g_ios_view_pts_h.load(std::memory_order_relaxed);
    if (vw <= 0) vw = 844;
    if (vh <= 0) vh = 390;
    uint32_t ui_w = (uint32_t)g_win_width;
    uint32_t ui_h = (uint32_t)g_win_height;
    float sx = 1.0f, sy = 1.0f;
    if (g_d3d9_device_created) {
        d3d9_get_ui_metrics(ui_w, ui_h, sx, sy);
    }
    if (ui_w == 0) ui_w = g_ios_screen_px_w.load(std::memory_order_relaxed);
    if (ui_h == 0) ui_h = g_ios_screen_px_h.load(std::memory_order_relaxed);
    gx = (int)((double)pt.x * (double)ui_w / (double)vw);
    gy = (int)((double)pt.y * (double)ui_h / (double)vh);
    gx = std::clamp(gx, 0, (int)ui_w);
    gy = std::clamp(gy, 0, (int)ui_h);
}

static inline uint32_t pack_lparam(int x, int y) {
    return ((uint32_t)(y & 0xFFFF) << 16) | (uint32_t)(x & 0xFFFF);
}

static void push_touch_mouse(uint32_t msg, CGPoint pt) {
    int gx = 0, gy = 0;
    scale_touch_to_guest(pt, gx, gy);
    g_ios_cursor_x.store(gx, std::memory_order_relaxed);
    g_ios_cursor_y.store(gy, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lk(g_ios_input_mtx);
    g_ios_win_msgs.push_back({msg, 0u, pack_lparam(gx, gy)});
}

// ============================================================================
// Native Metal UIView + Touch Controls Overlay
// ============================================================================

@interface SCITMetalView : UIView
@end

@implementation SCITMetalView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.userInteractionEnabled = YES;
        self.backgroundColor = [UIColor blackColor];
        self.contentScaleFactor = (CGFloat)g_ios_screen_scale.load(std::memory_order_relaxed);
    }
    return self;
}
@end

@interface SCITTouchOverlayView : UIView
@property (nonatomic, strong) UIView* stickBase;
@property (nonatomic, strong) UIView* stickKnob;
@property (nonatomic, strong) UIView* jumpBtn;
@property (nonatomic, strong) UIButton* pauseBtn;
@property (nonatomic, strong) UIButton* togglePadBtn;
@property (nonatomic, assign) BOOL controlsVisible;
@property (nonatomic, strong) UITouch* stickTouch;
@property (nonatomic, strong) UITouch* jumpTouch;
@property (nonatomic, strong) UITouch* dragTouch;
@property (nonatomic, assign) CGPoint dragLastPt;
@property (nonatomic, assign) BOOL dragMovedSignificantly;
@end

@implementation SCITTouchOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor clearColor];
        self.controlsVisible = YES;

        // Virtual analog thumbstick (bottom-left)
        self.stickBase = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 124, 124)];
        self.stickBase.layer.cornerRadius = 62;
        self.stickBase.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        self.stickBase.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.stickBase.layer.borderWidth = 2.0;
        self.stickBase.userInteractionEnabled = NO;
        [self addSubview:self.stickBase];

        self.stickKnob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
        self.stickKnob.layer.cornerRadius = 26;
        self.stickKnob.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.45];
        self.stickKnob.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.75].CGColor;
        self.stickKnob.layer.borderWidth = 1.5;
        self.stickKnob.userInteractionEnabled = NO;
        [self addSubview:self.stickKnob];

        // Jump button (bottom-right) — neutral frosted glass matching thumbstick & Apple HIG
        self.jumpBtn = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 78, 78)];
        self.jumpBtn.layer.cornerRadius = 39;
        self.jumpBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
        self.jumpBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
        self.jumpBtn.layer.borderWidth = 2.0;
        self.jumpBtn.userInteractionEnabled = NO;
        UILabel* jumpLbl = [[UILabel alloc] initWithFrame:self.jumpBtn.bounds];
        jumpLbl.text = @"JUMP";
        jumpLbl.textAlignment = NSTextAlignmentCenter;
        jumpLbl.font = [UIFont boldSystemFontOfSize:14];
        jumpLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.92];
        [self.jumpBtn addSubview:jumpLbl];
        [self addSubview:self.jumpBtn];

        // Top-left Pause (Esc) button
        self.pauseBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        [self.pauseBtn setTitle:@"II" forState:UIControlStateNormal];
        self.pauseBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
        self.pauseBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
        self.pauseBtn.layer.cornerRadius = 16;
        self.pauseBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.pauseBtn.layer.borderWidth = 1.0;
        [self.pauseBtn addTarget:self action:@selector(onPauseTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:self.pauseBtn];

        // Top-right Toggle Touch Controls button
        self.togglePadBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        [self.togglePadBtn setTitle:@"PAD" forState:UIControlStateNormal];
        self.togglePadBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
        self.togglePadBtn.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
        self.togglePadBtn.layer.cornerRadius = 16;
        self.togglePadBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.togglePadBtn.layer.borderWidth = 1.0;
        [self.togglePadBtn addTarget:self action:@selector(onTogglePadTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:self.togglePadBtn];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    UIEdgeInsets sa = self.safeAreaInsets;
    CGFloat leftPad   = std::max<CGFloat>(24.0, sa.left + 12.0);
    CGFloat rightPad  = std::max<CGFloat>(24.0, sa.right + 12.0);
    CGFloat bottomPad = std::max<CGFloat>(24.0, sa.bottom + 12.0);
    CGFloat topPad    = std::max<CGFloat>(14.0, sa.top + 8.0);

    self.stickBase.center = CGPointMake(leftPad + 62.0, b.size.height - bottomPad - 62.0);
    if (!self.stickTouch) {
        self.stickKnob.center = self.stickBase.center;
    }
    self.jumpBtn.center = CGPointMake(b.size.width - rightPad - 44.0, b.size.height - bottomPad - 48.0);
    self.pauseBtn.frame = CGRectMake(leftPad, topPad, 40, 32);
    self.togglePadBtn.frame = CGRectMake(b.size.width - rightPad - 48, topPad, 48, 32);

    g_ios_view_pts_w.store((int)std::lround(b.size.width), std::memory_order_relaxed);
    g_ios_view_pts_h.store((int)std::lround(b.size.height), std::memory_order_relaxed);
}

- (void)setOverlayHidden:(BOOL)hidden {
    self.controlsVisible = !hidden;
    self.stickBase.hidden = hidden;
    self.stickKnob.hidden = hidden;
    self.jumpBtn.hidden = hidden;
    self.togglePadBtn.alpha = hidden ? 0.45 : 0.90;
    if (hidden) {
        self.stickTouch = nil;
        self.jumpTouch = nil;
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_vstick_x = 0.0f;
        g_vstick_y = 0.0f;
        g_vbtn_jump = false;
        g_ios_dik_keys[0x39] = 0; // DIK_SPACE
    }
}

- (void)onTogglePadTapped {
    BOOL nextHidden = self.controlsVisible;
    [self setOverlayHidden:nextHidden];
    [[NSUserDefaults standardUserDefaults] setBool:nextHidden forKey:@"SCITTouchPadHidden"];
}

- (void)onPauseTapped {
    // Pulse Esc key + XInput Start for 120ms so both menus and gameplay pause respond cleanly
    {
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_vbtn_pause = true;
        g_ios_dik_keys[0x01] = 0x80u; // DIK_ESCAPE
        g_ios_win_msgs.push_back({0x0100u /*WM_KEYDOWN*/, 0x1Bu /*VK_ESCAPE*/, 0u});
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_vbtn_pause = false;
        g_ios_dik_keys[0x01] = 0x00u;
        g_ios_win_msgs.push_back({0x0101u /*WM_KEYUP*/, 0x1Bu /*VK_ESCAPE*/, 0u});
    });
}

- (void)updateStickForPoint:(CGPoint)pt {
    CGPoint c = self.stickBase.center;
    CGFloat dx = pt.x - c.x;
    CGFloat dy = pt.y - c.y;
    CGFloat maxR = 46.0;
    CGFloat dist = std::hypot(dx, dy);
    if (dist > maxR && dist > 0.001) {
        dx = dx * (maxR / dist);
        dy = dy * (maxR / dist);
    }
    self.stickKnob.center = CGPointMake(c.x + dx, c.y + dy);

    float nx = (float)(dx / maxR);
    float ny = (float)(-dy / maxR); // +1 = UP
    if (std::fabs(nx) < 0.12f) nx = 0.0f;
    if (std::fabs(ny) < 0.12f) ny = 0.0f;

    std::lock_guard<std::mutex> lk(g_ios_input_mtx);
    g_vstick_x = nx;
    g_vstick_y = ny;
    // Also mirror stick to WASD/Arrow keys for menus & keyboard bindings
    g_ios_dik_keys[0x11] = (ny >  0.30f) ? 0x80u : 0x00u; // W
    g_ios_dik_keys[0x1F] = (ny < -0.30f) ? 0x80u : 0x00u; // S
    g_ios_dik_keys[0x1E] = (nx < -0.30f) ? 0x80u : 0x00u; // A
    g_ios_dik_keys[0x20] = (nx >  0.30f) ? 0x80u : 0x00u; // D
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    for (UITouch* t in touches) {
        CGPoint pt = [t locationInView:self];
        if (self.controlsVisible) {
            CGRect stickHit = CGRectInset(self.stickBase.frame, -22, -22);
            CGRect jumpHit  = CGRectInset(self.jumpBtn.frame, -14, -14);
            if (!self.stickTouch && CGRectContainsPoint(stickHit, pt)) {
                self.stickTouch = t;
                [self updateStickForPoint:pt];
                continue;
            }
            if (!self.jumpTouch && CGRectContainsPoint(jumpHit, pt)) {
                self.jumpTouch = t;
                self.jumpBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.45];
                std::lock_guard<std::mutex> lk(g_ios_input_mtx);
                g_vbtn_jump = true;
                g_ios_dik_keys[0x39] = 0x80u; // DIK_SPACE
                continue;
            }
        }
        // Any other touch: acts as direct menu click AND right-side camera drag!
        if (!self.dragTouch) {
            self.dragTouch = t;
            self.dragLastPt = pt;
            self.dragMovedSignificantly = NO;
            push_touch_mouse(0x0200u /*WM_MOUSEMOVE*/, pt);
            std::lock_guard<std::mutex> lk(g_ios_input_mtx);
            g_tm_finger_down = true;
            g_tm_phase = TM_HOVER_1;
            g_ios_mouse_dx = 0;
            g_ios_mouse_dy = 0;
            g_ios_mouse_btns[0] = 0x00u;
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    for (UITouch* t in touches) {
        CGPoint pt = [t locationInView:self];
        if (t == self.stickTouch) {
            [self updateStickForPoint:pt];
        } else if (t == self.dragTouch) {
            CGFloat dx = pt.x - self.dragLastPt.x;
            CGFloat dy = pt.y - self.dragLastPt.y;
            self.dragLastPt = pt;
            if (std::hypot(dx, dy) > 4.0) self.dragMovedSignificantly = YES;
            push_touch_mouse(0x0200u /*WM_MOUSEMOVE*/, pt);
            std::lock_guard<std::mutex> lk(g_ios_input_mtx);
            g_ios_mouse_dx += (int32_t)std::lround(dx * 2.0);
            g_ios_mouse_dy += (int32_t)std::lround(dy * 2.0);
        }
    }
}

- (void)finishTouches:(NSSet<UITouch*>*)touches {
    for (UITouch* t in touches) {
        CGPoint pt = [t locationInView:self];
        if (t == self.stickTouch) {
            self.stickTouch = nil;
            self.stickKnob.center = self.stickBase.center;
            std::lock_guard<std::mutex> lk(g_ios_input_mtx);
            g_vstick_x = 0.0f;
            g_vstick_y = 0.0f;
            g_ios_dik_keys[0x11] = g_ios_dik_keys[0x1F] = g_ios_dik_keys[0x1E] = g_ios_dik_keys[0x20] = 0;
        } else if (t == self.jumpTouch) {
            self.jumpTouch = nil;
            self.jumpBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
            std::lock_guard<std::mutex> lk(g_ios_input_mtx);
            g_vbtn_jump = false;
            g_ios_dik_keys[0x39] = 0;
        } else if (t == self.dragTouch) {
            self.dragTouch = nil;
            push_touch_mouse(0x0202u /*WM_LBUTTONUP*/, pt);
            std::lock_guard<std::mutex> lk(g_ios_input_mtx);
            g_tm_finger_down = false;
            if (g_tm_phase == TM_HELD) {
                g_tm_phase = TM_IDLE;
                g_ios_mouse_btns[0] = 0;
            }
            // If finger lifted before TM_DOWN_PENDING ran, keep state machine alive so the quick tap
            // still completes HOVER_1 -> HOVER_2 -> DOWN (1 frame) -> UP cleanly without being swallowed!
        }
    }
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    [self finishTouches:touches];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    (void)event;
    [self finishTouches:touches];
}

@end

// ============================================================================
// Landscape ViewController & UIApplicationDelegate
// ============================================================================

@interface SCITGameViewController : UIViewController
@property (nonatomic, strong) SCITMetalView* metalView;
@property (nonatomic, strong) SCITTouchOverlayView* touchOverlay;
@end

@implementation SCITGameViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.metalView = [[SCITMetalView alloc] initWithFrame:self.view.bounds];
    self.metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.metalView];
    g_ios_metal_layer = (CAMetalLayer*)self.metalView.layer;

    self.touchOverlay = [[SCITTouchOverlayView alloc] initWithFrame:self.view.bounds];
    self.touchOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.touchOverlay];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)shouldAutorotate { return YES; }

@end

@interface SCITSceneDelegate : UIResponder <UIWindowSceneDelegate, CAMetalDisplayLinkDelegate>
@property (nonatomic, strong) UIWindow* window;
@property (nonatomic, strong) SCITGameViewController* rootVC;
@property (nonatomic, strong) CADisplayLink* displayLink;
@property (nonatomic, strong) CAMetalDisplayLink* metalDisplayLink API_AVAILABLE(ios(17.0));
- (void)startDisplayLink;
@end

static __weak SCITSceneDelegate* g_active_scene_delegate = nil;

@interface SCITiOSAppDelegate : UIResponder <UIApplicationDelegate>
@end

static void* ios_game_thread_entry(void* arg) {
    (void)arg;
    pthread_setname_np("SCITGameMain");
    // Pin game loop to Apple Silicon Performance cores (prevents post-background E-core demotion)
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    @autoreleasepool {
        scit_run_game_main(g_saved_argc, g_saved_argv);
    }
    return nullptr;
}

static dispatch_once_t g_game_thread_once;

@implementation SCITSceneDelegate

- (void)onDisplayLinkTick:(CADisplayLink*)link {
    double dt = link.targetTimestamp - link.timestamp;
    if (dt > 0.001 && dt < 0.2) {
        g_ios_live_dl_hz.store((uint32_t)std::lround(1.0 / dt), std::memory_order_relaxed);
    }
}

- (void)metalDisplayLink:(CAMetalDisplayLink*)link needsUpdate:(CAMetalDisplayLinkUpdate*)update API_AVAILABLE(ios(17.0)) {
    (void)link;
    double ts = update.targetPresentationTimestamp;
    if (g_ios_prev_dl_ts > 0.0) {
        double dt = ts - g_ios_prev_dl_ts;
        if (dt > 0.001 && dt < 0.2) {
            g_ios_live_dl_hz.store((uint32_t)std::lround(1.0 / dt), std::memory_order_relaxed);
        }
    }
    g_ios_prev_dl_ts = ts;

    if (g_ios_backgrounded.load(std::memory_order_acquire)) return;
    std::lock_guard<std::mutex> lk(g_ios_drawable_mtx);
    if (g_ios_pending_drawable == nil) {
        g_ios_pending_drawable = update.drawable;
        g_ios_drawable_cv.notify_one();
    }
}

- (void)startDisplayLink {
    uint32_t maxHz = g_ios_refresh_hz.load(std::memory_order_relaxed);
    if (maxHz < 60u) maxHz = 60u;
    float minHz = (maxHz >= 120u) ? 80.0f : 60.0f;

    if (@available(iOS 17.0, *)) {
        if (g_ios_metal_layer && g_ios_metal_configured.load(std::memory_order_acquire)) {
            if (self.displayLink) {
                [self.displayLink invalidate];
                self.displayLink = nil;
            }
            if (self.metalDisplayLink) {
                [self.metalDisplayLink invalidate];
                self.metalDisplayLink = nil;
            }
            {
                std::lock_guard<std::mutex> lk(g_ios_drawable_mtx);
                g_ios_pending_drawable = nil;
            }
            g_ios_prev_dl_ts = 0.0;
            g_ios_metal_layer.opaque = YES;
            g_ios_metal_layer.framebufferOnly = YES;
            CAMetalDisplayLink* mdl = [[CAMetalDisplayLink alloc] initWithMetalLayer:g_ios_metal_layer];
            mdl.delegate = self;
            mdl.preferredFrameLatency = 2.0f;
            mdl.preferredFrameRateRange = CAFrameRateRangeMake(minHz, (float)maxHz, (float)maxHz);
            mdl.paused = NO;
            [mdl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            self.metalDisplayLink = mdl;
            g_ios_using_metal_dl.store(true, std::memory_order_release);
            std::printf("[iOS] Started CAMetalDisplayLink (range=%.0f..%.0fHz, preferred=%.0fHz)\n",
                        (double)minHz, (double)maxHz, (double)maxHz);
            return;
        }
    }

    // Fallback (iOS < 17 or before CAMetalLayer.device is initialized)
    if (self.displayLink) {
        [self.displayLink invalidate];
        self.displayLink = nil;
    }
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLinkTick:)];
    if (@available(iOS 15.0, *)) {
        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(minHz, (float)maxHz, (float)maxHz);
    } else {
        self.displayLink.preferredFramesPerSecond = (NSInteger)maxHz;
    }
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)stopDisplayLink {
    if (@available(iOS 17.0, *)) {
        if (self.metalDisplayLink) {
            [self.metalDisplayLink invalidate];
            self.metalDisplayLink = nil;
        }
    }
    g_ios_using_metal_dl.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(g_ios_drawable_mtx);
        g_ios_pending_drawable = nil;
    }
    g_ios_drawable_cv.notify_all();
    if (self.displayLink) {
        [self.displayLink invalidate];
        self.displayLink = nil;
    }
}

- (void)refreshControllerState {
    GCController* ctrl = [GCController controllers].firstObject;
    {
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_ios_controller = ctrl;
    }
    BOOL hasCtrl = (ctrl != nil);
    BOOL userHidPad = [[NSUserDefaults standardUserDefaults] boolForKey:@"SCITTouchPadHidden"];
    std::printf("[iOS] GameController %s\n", hasCtrl ? "CONNECTED" : "disconnected");
    if (self.rootVC.touchOverlay) {
        [self.rootVC.touchOverlay setOverlayHidden:(hasCtrl || userHidPad)];
    }
}

- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session options:(UISceneConnectionOptions*)connectionOptions {
    (void)session;
    (void)connectionOptions;
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene* windowScene = (UIWindowScene*)scene;

    UIScreen* scr = windowScene.screen;
    // Render at crisp 2.0x Retina (e.g. 1864x860 on iPhone 14 Pro Max instead of 3.0x 2796x1290):
    // 2.25x fewer pixels shaded per frame prevents A16 thermal throttling & 30 FPS fallback while preserving Retina sharpness.
    CGFloat nativeScale = scr.nativeScale;
    CGFloat renderScale = (nativeScale > 2.0) ? 2.0 : std::max<CGFloat>(1.0, nativeScale);
    CGRect sb = scr.bounds;
    CGFloat ptsW = std::max(sb.size.width, sb.size.height);
    CGFloat ptsH = std::min(sb.size.width, sb.size.height);
    uint32_t rw = (uint32_t)std::lround(ptsW * renderScale);
    uint32_t rh = (uint32_t)std::lround(ptsH * renderScale);
    rw &= ~1u;
    rh &= ~1u;
    g_ios_screen_px_w.store(rw, std::memory_order_relaxed);
    g_ios_screen_px_h.store(rh, std::memory_order_relaxed);
    g_ios_screen_scale.store((float)renderScale, std::memory_order_relaxed);
    // Match the display's native refresh rate (120Hz on ProMotion iPhones, 60Hz on standard models)
    NSInteger maxFps = scr.maximumFramesPerSecond;
    g_ios_refresh_hz.store((maxFps >= 60 && maxFps <= 240) ? (uint32_t)maxFps : 60u, std::memory_order_relaxed);

    ios_configure_audio_session();

    self.window = [[UIWindow alloc] initWithWindowScene:windowScene];
    self.rootVC = [[SCITGameViewController alloc] init];
    self.window.rootViewController = self.rootVC;
    [self.window makeKeyAndVisible];
    [self.rootVC.view layoutIfNeeded];
    g_active_scene_delegate = self;

    [self startDisplayLink];

    // Prevent iPhone screen from auto-locking while playing with a Bluetooth controller
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    // Observe physical gamepads (Xbox, PS5 DualSense, Backbone, MFi)
    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(refreshControllerState) name:GCControllerDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(refreshControllerState) name:GCControllerDidDisconnectNotification object:nil];
    [self refreshControllerState];

    std::printf("[iOS] Initialized native UIWindowScene Metal view (%ux%u @ %uHz, renderScale=%.1fx native=%.1fx)\n",
                rw, rh, g_ios_refresh_hz.load(), (double)renderScale, (double)nativeScale);

    // Notify guest Win32 message loop that the application window is active (matches macOS WM_ACTIVATEAPP)
    {
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_ios_win_msgs.push_back({0x001Cu /*WM_ACTIVATEAPP*/, 1u, 0u});
    }

    dispatch_once(&g_game_thread_once, ^{
        // Launch lifted game on dedicated 8 MB stack thread with User Interactive QoS (P-cores)
        pthread_t th;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, 8u * 1024u * 1024u);
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_create(&th, &attr, ios_game_thread_entry, nullptr);
        pthread_attr_destroy(&attr);
        pthread_detach(th);
    });
}

- (void)sceneWillResignActive:(UIScene*)scene {
    (void)scene;
    std::printf("[iOS] sceneWillResignActive (thermal=%d)\n", ios_get_thermal_state());
    g_ios_backgrounded.store(true, std::memory_order_release);
    ios_clock_set_paused(true);
    [self stopDisplayLink];
    fmod_ios_set_paused(true);
    win32_flush_guest_settings_to_ini();
    d3d9_ios_wait_for_gpu_idle();
}

- (void)sceneDidEnterBackground:(UIScene*)scene {
    (void)scene;
    std::printf("[iOS] sceneDidEnterBackground (thermal=%d)\n", ios_get_thermal_state());
    g_ios_backgrounded.store(true, std::memory_order_release);
    ios_clock_set_paused(true);
    [self stopDisplayLink];
    fmod_ios_set_paused(true);
    win32_flush_guest_settings_to_ini();
    d3d9_ios_wait_for_gpu_idle();
}

- (void)sceneWillEnterForeground:(UIScene*)scene {
    (void)scene;
    // Stay paused until sceneDidBecomeActive: finishes restoring the display & compositor,
    // preventing mid-transition Metal stalls that lock ProMotion down to 30/60 Hz.
    std::printf("[iOS] sceneWillEnterForeground\n");
}

- (void)sceneDidBecomeActive:(UIScene*)scene {
    (void)scene;
    std::printf("[iOS] sceneDidBecomeActive (thermal=%d)\n", ios_get_thermal_state());
    bool wasBg = g_ios_backgrounded.exchange(false, std::memory_order_acq_rel);
    ios_clock_set_paused(false);
    BOOL needStart = wasBg;
    if (@available(iOS 17.0, *)) {
        if (!self.metalDisplayLink) needStart = YES;
    } else if (!self.displayLink) {
        needStart = YES;
    }
    if (needStart) {
        [self startDisplayLink];
    }
    fmod_ios_set_paused(false);
    {
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        g_ios_win_msgs.push_back({0x001Cu /*WM_ACTIVATEAPP*/, 1u, 0u});
    }
    // Re-assert 120Hz range once the app-switch transition settles if ProMotion initially dipped
    __weak SCITSceneDelegate* weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SCITSceneDelegate* strongSelf = weakSelf;
        if (!strongSelf || g_ios_backgrounded.load(std::memory_order_acquire)) return;
        uint32_t wantHz = g_ios_refresh_hz.load(std::memory_order_relaxed);
        uint32_t liveHz = g_ios_live_dl_hz.load(std::memory_order_relaxed);
        if (wantHz >= 120u && liveHz > 0u && liveHz < 90u) {
            std::printf("[iOS] ProMotion settled at %uHz after resume; re-asserting %uHz CAMetalDisplayLink\n", liveHz, wantHz);
            [strongSelf startDisplayLink];
        }
    });
}

- (void)sceneDidDisconnect:(UIScene*)scene {
    (void)scene;
    win32_flush_guest_settings_to_ini();
    [self stopDisplayLink];
}

@end

@implementation SCITiOSAppDelegate

- (BOOL)application:(UIApplication*)application didFinishLaunchingWithOptions:(NSDictionary*)launchOptions {
    (void)application;
    (void)launchOptions;
    return YES;
}

- (UISceneConfiguration*)application:(UIApplication*)application
    configurationForConnectingSceneSession:(UISceneSession*)connectingSceneSession
                                   options:(UISceneConnectionOptions*)options {
    (void)application;
    (void)options;
    UISceneConfiguration* cfg = [[UISceneConfiguration alloc] initWithName:@"Default Configuration"
                                                               sessionRole:connectingSceneSession.role];
    cfg.delegateClass = [SCITSceneDelegate class];
    return cfg;
}

@end

// ============================================================================
// C++ Platform Bridge API
// ============================================================================

void* ios_get_metal_layer() {
    return (__bridge void*)g_ios_metal_layer;
}

void ios_metal_layer_ready() {
    g_ios_metal_configured.store(true, std::memory_order_release);
    dispatch_block_t blk = ^{
        SCITSceneDelegate* sd = g_active_scene_delegate;
        if (sd && !g_ios_backgrounded.load(std::memory_order_acquire)) {
            [sd startDisplayLink];
        }
    };
    if ([NSThread isMainThread]) blk();
    else dispatch_async(dispatch_get_main_queue(), blk);
}

void* ios_acquire_next_drawable() {
    if (g_ios_backgrounded.load(std::memory_order_acquire)) return nullptr;
    if (g_ios_using_metal_dl.load(std::memory_order_acquire)) {
        // Never call -[CAMetalLayer nextDrawable] while CAMetalDisplayLink is active
        // (Apple throws CAMetalLayerInvalidOperation). Wait cleanly for the next display-link drawable.
        std::unique_lock<std::mutex> lk(g_ios_drawable_mtx);
        while (g_ios_pending_drawable == nil &&
               !g_ios_backgrounded.load(std::memory_order_acquire) &&
               g_ios_using_metal_dl.load(std::memory_order_acquire)) {
            g_ios_drawable_cv.wait_for(lk, std::chrono::milliseconds(50));
        }
        if (g_ios_pending_drawable != nil) {
            id<CAMetalDrawable> d = g_ios_pending_drawable;
            g_ios_pending_drawable = nil;
            return (void*)CFBridgingRetain(d);
        }
        return nullptr;
    }
    if (!g_ios_metal_layer) return nullptr;
    id<CAMetalDrawable> d = [g_ios_metal_layer nextDrawable];
    return d ? (void*)CFBridgingRetain(d) : nullptr;
}

uint32_t ios_get_live_display_hz() {
    return g_ios_live_dl_hz.load(std::memory_order_relaxed);
}

void ios_get_screen_pixels(uint32_t& out_w, uint32_t& out_h) {
    out_w = g_ios_screen_px_w.load(std::memory_order_relaxed);
    out_h = g_ios_screen_px_h.load(std::memory_order_relaxed);
}

float ios_get_screen_scale() {
    return g_ios_screen_scale.load(std::memory_order_relaxed);
}

uint32_t ios_get_display_refresh_hz() {
    return g_ios_refresh_hz.load(std::memory_order_relaxed);
}

void ios_get_view_points(int& out_w, int& out_h) {
    out_w = g_ios_view_pts_w.load(std::memory_order_relaxed);
    out_h = g_ios_view_pts_h.load(std::memory_order_relaxed);
}

bool ios_is_backgrounded() {
    return g_ios_backgrounded.load(std::memory_order_acquire);
}

void ios_configure_audio_session() {
    @autoreleasepool {
        AVAudioSession* session = [AVAudioSession sharedInstance];
        NSError* err = nil;
        [session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers
                       error:&err];
        [session setActive:YES error:&err];
    }
}

std::string ios_get_bundle_game_dir() {
    @autoreleasepool {
        NSString* p = [[NSBundle mainBundle] pathForResource:@"GameData" ofType:nil];
        if (p && p.length > 0) return std::string([p UTF8String]);
        NSString* res = [[NSBundle mainBundle] resourcePath];
        if (res && res.length > 0) return std::string([res UTF8String]) + "/GameData";
        return "";
    }
}

std::string ios_get_save_dir() {
    @autoreleasepool {
        NSArray<NSString*>* dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
        if (dirs.count > 0) {
            return std::string([dirs[0] UTF8String]) + "/SantaClausInTrouble";
        }
        const char* home = std::getenv("HOME");
        return std::string(home ? home : "/tmp") + "/Library/Application Support/SantaClausInTrouble";
    }
}

static inline int16_t float_to_s16(float v) {
    float c = std::clamp(v, -1.0f, 1.0f);
    return (int16_t)std::lround(c * 32767.0f);
}

void ios_poll_gamepad(IosGamepadState& out) {
    out = IosGamepadState{};
    // Always report virtual/physical controller connected on iOS so touch analog stick works natively
    out.connected = true;

    std::lock_guard<std::mutex> lk(g_ios_input_mtx);
    float lx = g_vstick_x;
    float ly = g_vstick_y;
    float rx = 0.0f, ry = 0.0f;
    uint16_t btns = 0;
    if (g_vbtn_jump)   btns |= 0x1000u; // XINPUT_GAMEPAD_A
    if (g_vbtn_pause)  btns |= 0x0010u; // XINPUT_GAMEPAD_START
    if (g_vbtn_action) btns |= 0x4000u; // XINPUT_GAMEPAD_X

    if (g_ios_controller && g_ios_controller.extendedGamepad) {
        GCExtendedGamepad* gp = g_ios_controller.extendedGamepad;
        if (gp.dpad.up.pressed)    btns |= 0x0001u;
        if (gp.dpad.down.pressed)  btns |= 0x0002u;
        if (gp.dpad.left.pressed)  btns |= 0x0004u;
        if (gp.dpad.right.pressed) btns |= 0x0008u;
        if (gp.buttonMenu.pressed) btns |= 0x0010u; // Start
        if (gp.buttonOptions && gp.buttonOptions.pressed) btns |= 0x0020u; // Back
        if (gp.leftThumbstickButton && gp.leftThumbstickButton.pressed)   btns |= 0x0040u;
        if (gp.rightThumbstickButton && gp.rightThumbstickButton.pressed) btns |= 0x0080u;
        if (gp.leftShoulder.pressed)  btns |= 0x0100u;
        if (gp.rightShoulder.pressed) btns |= 0x0200u;
        if (gp.buttonA.pressed) btns |= 0x1000u;
        if (gp.buttonB.pressed) btns |= 0x2000u;
        if (gp.buttonX.pressed) btns |= 0x4000u;
        if (gp.buttonY.pressed) btns |= 0x8000u;

        out.left_trigger  = (uint8_t)std::lround(std::clamp(gp.leftTrigger.value, 0.0f, 1.0f) * 255.0f);
        out.right_trigger = (uint8_t)std::lround(std::clamp(gp.rightTrigger.value, 0.0f, 1.0f) * 255.0f);

        if (std::fabs(gp.leftThumbstick.xAxis.value) > std::fabs(lx)) lx = gp.leftThumbstick.xAxis.value;
        if (std::fabs(gp.leftThumbstick.yAxis.value) > std::fabs(ly)) ly = gp.leftThumbstick.yAxis.value;
        rx = gp.rightThumbstick.xAxis.value;
        ry = gp.rightThumbstick.yAxis.value;
    }

    out.buttons = btns;
    out.lx = float_to_s16(lx);
    out.ly = float_to_s16(ly);
    out.rx = float_to_s16(rx);
    out.ry = float_to_s16(ry);
}

void ios_poll_keyboard(uint8_t out_dik[256]) {
    std::lock_guard<std::mutex> lk(g_ios_input_mtx);
    std::memcpy(out_dik, g_ios_dik_keys, 256);
}

void ios_poll_mouse(int32_t& out_dx, int32_t& out_dy, int32_t& out_dz, uint8_t out_btns[4]) {
    std::lock_guard<std::mutex> lk(g_ios_input_mtx);
    out_dz = 0;
    switch (g_tm_phase) {
        case TM_HOVER_1:
            // Wake UI mouse mode (abs(dy) > 8) and hover tapped button before clicking
            out_dx = 0;
            out_dy = 24;
            g_ios_mouse_btns[0] = 0x00u;
            g_tm_phase = TM_HOVER_2;
            break;
        case TM_HOVER_2:
            out_dx = 0;
            out_dy = 24;
            g_ios_mouse_btns[0] = 0x00u;
            g_tm_phase = TM_DOWN_PENDING;
            break;
        case TM_DOWN_PENDING:
            // Guaranteed at least 1 full frame of MOUSE_DOWN at the exact tapped position
            out_dx = g_ios_mouse_dx;
            out_dy = g_ios_mouse_dy;
            g_ios_mouse_dx = 0;
            g_ios_mouse_dy = 0;
            g_ios_mouse_btns[0] = 0x80u;
            g_tm_phase = TM_HELD;
            break;
        case TM_HELD:
            out_dx = g_ios_mouse_dx;
            out_dy = g_ios_mouse_dy;
            g_ios_mouse_dx = 0;
            g_ios_mouse_dy = 0;
            if (!g_tm_finger_down) {
                g_ios_mouse_btns[0] = 0x00u;
                g_tm_phase = TM_IDLE;
            } else {
                g_ios_mouse_btns[0] = 0x80u;
            }
            break;
        case TM_IDLE:
        default:
            out_dx = g_ios_mouse_dx;
            out_dy = g_ios_mouse_dy;
            g_ios_mouse_dx = 0;
            g_ios_mouse_dy = 0;
            g_ios_mouse_btns[0] = 0x00u;
            break;
    }
    std::memcpy(out_btns, g_ios_mouse_btns, 4);
}

void ios_get_cursor_pos(int& out_x, int& out_y) {
    out_x = g_ios_cursor_x.load(std::memory_order_relaxed);
    out_y = g_ios_cursor_y.load(std::memory_order_relaxed);
}

void ios_drain_win_messages(void (*push_fn)(uint32_t msg, uint32_t wp, uint32_t lp)) {
    std::deque<IosTouchEvent> local;
    {
        std::lock_guard<std::mutex> lk(g_ios_input_mtx);
        local.swap(g_ios_win_msgs);
    }
    for (const auto& ev : local) {
        push_fn(ev.msg, ev.wparam, ev.lparam);
    }
}

int main(int argc, char** argv) {
    g_saved_argc = argc;
    g_saved_argv = argv;
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([SCITiOSAppDelegate class]));
    }
}

#endif // TARGET_OS_IOS
