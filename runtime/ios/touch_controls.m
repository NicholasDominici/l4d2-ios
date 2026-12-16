// Flat Portal 2 iOS Virtual Gamepad, Duo DS Deck host, Swipe-to-Look aiming,
// movable top-center Settings gear, FPS badge, CoreHaptics, Back-Tap & Gyro integration.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <SDL.h>
#include <SDL_syswm.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "env_ios.h"
#include "game_ios.h"
#include "gyro_ios.h"
#include "lifecycle_ios.h"
#include "metal_ios.h"
#include "scene_ios.h"
#include "touch_test.h"
#import "p2_aperture_skin.h"
#import "p2_fps_overlay.h"
#import "p2_haptics.h"
#import "p2_layout.h"
#import "p2_savestates_view.h"
#import "p2_settings_sheet.h"
#import "l4d2_lan_mp.h"

int rt_ios_game_ui_visible(void);            // game_state.c
extern _Atomic unsigned long rt_ios_frames;  // gl_ios.m / metal_ios.m
extern _Atomic int rt_ios_metal_active;      // metal_ios.m
void rt_ios_move_response_linear(int on);    // game_state.c
int rt_ios_move_response(void);              // game_state.c
void rt_ios_set_game_instructor(int on);     // game_state.c
int rt_ios_game_instructor(void);            // game_state.c

// ---- Unified iPhone Duo ergonomic geometry constants ----

static const CGFloat
    H_STICK_X     = 96.0,   // left stick center from outer edge
    H_FACE_X      = 96.0,   // right action diamond center from outer edge
    H_PAD_Y       = 96.0,   // stick & diamond center from bottom
    H_STICK_R     = 90.0,   // dynamic left stick radius
    H_KNOB_R      = 35.0,   // dynamic left stick knob radius
    H_STICK_GRAB  = 1.55,   // generous grab radius around left stick
    H_STICK_DRIFT = 0.65,   // max dynamic left stick center drift
    H_FULL        = 0.78,   // full tilt fraction
    H_DEAD        = 0.09,   // deadzone fraction
    H_FACE_GAP    = 54.0,   // action diamond button offset from center
    H_FACE_R      = 31.5,   // action button radius
    H_LOOK_R      = 50.0,   // floating swipe reticle radius
    H_LOOK_KNOB_R = 16.0,   // floating reticle center ring radius
    H_TRIG_Y      = 30.0,   // top trigger & system row Y
    H_PILL_DX     = 58.0,   // Save / Pause pill offset from midline
    H_MENU_R      = 16.5;   // movable top-center gear button radius

static const float kStickLookSpeed          = 85.0f;
static const float kTrackpadLookSpeed       = 3.4f;
static const CFTimeInterval kCrouchTapMax   = 0.24;

static NSString *const kTrackpadKey     = @"P2TouchTrackpad";
static NSString *const kLookSpeedKey    = @"P2TouchLook";
static NSString *const kGearPositionKey = @"P2GearPosition";
static NSString *const kVisModeKey      = @"P2TouchVisMode";
static NSString *const kInstructorKey   = @"P2GameInstructor";

// ---- SDL Virtual Left-Stick Pad (analog walk with linear response) ----

static SDL_Joystick *create_virtual_pad(void) {
    SDL_VirtualJoystickDesc desc = {0};
    desc.version = SDL_VIRTUAL_JOYSTICK_DESC_VERSION;
    desc.type = SDL_JOYSTICK_TYPE_GAMECONTROLLER;
    desc.naxes = 2;
    desc.axis_mask = (1u << SDL_CONTROLLER_AXIS_LEFTX) | (1u << SDL_CONTROLLER_AXIS_LEFTY);
    desc.name = (rt_ios_current_game()->layout == RT_IOS_LAYOUT_L4D2)
        ? "Left 4 Dead 2 Touch Controls"
        : "Portal 2 Touch Controls";
    int index = SDL_JoystickAttachVirtualEx(&desc);
    SDL_Joystick *pad = index < 0 ? NULL : SDL_JoystickOpen(index);
    if (index >= 0 && !pad) SDL_JoystickDetachVirtual(index);
    fprintf(stderr, "[ios] virtual analog pad: %s\n", pad ? "ready" : SDL_GetError());
    return pad;
}

static void replug_physical_controllers(void) {
    for (int i = 0; i < SDL_NumJoysticks(); ++i) {
        if (!SDL_IsGameController(i)) continue;
        SDL_Event event = {0};
        event.type = SDL_CONTROLLERDEVICEREMOVED;
        event.cdevice.which = SDL_JoystickGetDeviceInstanceID(i);
        SDL_PushEvent(&event);
        event.type = SDL_CONTROLLERDEVICEADDED;
        event.cdevice.which = i;
        SDL_PushEvent(&event);
        fprintf(stderr, "[ios] replugged hardware controller %d (%s) to player 1\n",
                i, SDL_JoystickNameForIndex(i));
    }
}

static void remove_virtual_pad(SDL_Joystick *pad) {
    SDL_JoystickID id = SDL_JoystickInstanceID(pad);
    SDL_JoystickClose(pad);
    for (int i = 0; i < SDL_NumJoysticks(); ++i) {
        if (SDL_JoystickGetDeviceInstanceID(i) == id) {
            SDL_JoystickDetachVirtual(i);
            break;
        }
    }
    fprintf(stderr, "[ios] virtual analog pad detached\n");
    replug_physical_controllers();
}

static const CGFloat kMinWalk = 40.0 / 175.0;
static const CGFloat kAxisThreshold = 0.15;

static Sint16 encode_walk_axis(CGFloat speed, int response) {
    CGFloat s = fmin(1.0, fabs(speed));
    CGFloat t = s;
    if (s < 1e-3) return 0;
    if (response != 0) t = s <= 0.3 ? 2.0 * s : s < 0.45 ? 0.6 : fmax(s, 0.601);
    return (Sint16)lround(copysign(kAxisThreshold + (1.0 - kAxisThreshold) * fmin(1.0, t), speed) * 32767.0);
}

// Smoothstep trackpad acceleration.
static float trackpad_gain(double speed) {
    const double low = 300.0, high = 1500.0, maxGain = 2.4;
    double t = fmin(1.0, fmax(0.0, (speed - low) / (high - low)));
    return (float)(1.0 + (maxGain - 1.0) * (t * t * (3.0 - 2.0 * t)));
}

// Held transient input (at least 2 rendered frames + hold duration so Source VGUI never drops clicks).
typedef struct {
    int active;
    int code;
    CFTimeInterval at;
    unsigned long frames;
} P2Held;

static void held_begin(P2Held *h, int code) {
    h->active = 1;
    h->code = code;
    h->at = CACurrentMediaTime();
    h->frames = rt_ios_frames;
}

static BOOL held_due(const P2Held *h, CFTimeInterval hold) {
    return CACurrentMediaTime() - h->at >= hold && rt_ios_frames >= h->frames + 2;
}

static BOOL sensors_wanted(CFTimeInterval *idle_since, BOOL playing, CFTimeInterval now) {
    if (playing) *idle_since = 0;
    else if (!*idle_since) *idle_since = now;
    return playing || (now - *idle_since < 2.0 && !rt_ios_app_state());
}

// ---- Movable Gear Button ----

@interface P2MenuButton : UIButton
@end
@implementation P2MenuButton
@end

// ---- Touch tracking slots ----

typedef NS_ENUM(NSInteger, P2TouchRole) {
    P2TouchNone = 0,
    P2TouchButton,
    P2TouchFace,
    P2TouchMoveStick,
    P2TouchLookSwipe,
};

typedef struct {
    __unsafe_unretained UITouch *touch;
    P2TouchRole role;
    int buttonIndex;
    CGPoint origin;
    CGPoint point;
    CGPoint prevPoint;
    NSTimeInterval prevStamp;
    double smoothSpeed;
} P2TouchSlot;

#define P2_MAX_TOUCHES 16

static CGFloat pt_dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }

static CGFloat rect_dist(CGPoint p, CGRect r) {
    CGFloat dx = MAX(MAX(CGRectGetMinX(r) - p.x, 0.0), p.x - CGRectGetMaxX(r));
    CGFloat dy = MAX(MAX(CGRectGetMinY(r) - p.y, 0.0), p.y - CGRectGetMaxY(r));
    return hypot(dx, dy);
}

static void eval_stick(CGPoint origin, CGFloat R, CGPoint pt, CGFloat dead, CGFloat full,
                       float *outX, float *outY, CGPoint *outVis) {
    CGFloat dx = pt.x - origin.x, dy = pt.y - origin.y;
    CGFloat d = hypot(dx, dy);
    CGFloat clamped = MIN(d, R);
    if (d > 0.001) {
        outVis->x = dx * (clamped / d);
        outVis->y = dy * (clamped / d);
    } else {
        *outVis = CGPointZero;
    }
    CGFloat frac = R > 0.001 ? d / R : 0.0;
    if (frac <= dead || d <= 0.001) {
        *outX = 0.0f; *outY = 0.0f;
        return;
    }
    CGFloat mag = MIN((frac - dead) / MAX(full - dead, 0.05), 1.0);
    *outX = (float)((dx / d) * mag);
    *outY = (float)((dy / d) * mag);
}

@interface P2ApertureGamepadView : UIView
@property (nonatomic, strong) P2ApertureDSSkin *skin;
@property (nonatomic, strong) P2MenuButton *menuButton;
@property (nonatomic, strong) P2FPSOverlay *fpsOverlay;
@property (nonatomic) P2Layout currentLayout;
@property (nonatomic) P2FlatSkinGeometry geom;
@property (nonatomic) BOOL trackpadMode;
@property (nonatomic) float lookSpeed;
@property (nonatomic) NSInteger visMode;
@property (nonatomic) BOOL settingsOpen;
- (instancetype)initWithWindow:(SDL_Window *)window host:(UIView *)hostView;
- (void)rehost;
- (void)resetLookCarry;
@end

static P2ApertureGamepadView *g_gamepad;

@implementation P2ApertureGamepadView {
    SDL_Window *_sdlWindow;
    Uint32 _windowID;
    UIView *_sdlHost;
    NSTimer *_tick;

    P2TouchSlot _slots[P2_MAX_TOUCHES];
    int _slotCount;
    uint32_t _lastButtonMask;

    // Input state
    BOOL _wasd[4];
    SDL_Joystick *_vpad;
    BOOL _vpadRefused;
    Sint16 _vpadAxes[2];
    int _vpadResponse;
    CGFloat _testMove;

    BOOL _menuVisible;
    BOOL _isL4D2;
    BOOL _flashlightOn;
    BOOL _squadHosting;
    int _squadNearbyCount;
    CFTimeInterval _lastSquadPollAt;
    UIButton *_menuSquadButton;
    BOOL _physicalPad;
    BOOL _hardwareConnected;
    BOOL _userRevealedOverHardware;

    // Smart hybrid crouch state (quick tap < 0.24s latches; longer hold is momentary)
    BOOL _crouchLatched;
    BOOL _crouchHeldByButton;
    BOOL _crouchWasLatchedAtDown;
    CFTimeInterval _crouchDownAt;

    float _lookCarry[2];
    float _trackballVel[2];
    BOOL _trackballActive;
    NSTimeInterval _lastLookMoveAt;
    CFTimeInterval _lastStepAt;
    P2Held _heldKey;
    BOOL _padSaveComboHeld;
    BOOL _saveDockWasOpen;
    CFTimeInterval _gyroIdleSince;

    // Movable gear button state
    BOOL _gearMoved;
    CGPoint _gearNormPos;
    BOOL _gearDragging;
#if TARGET_OS_SIMULATOR
    NSArray<NSString *> *_verifyLines;
    NSUInteger _verifyIndex;
    BOOL _verifyLoaded;
    BOOL _verifyRunning;
    CFTimeInterval _verifyStepEnd;
    CFTimeInterval _verifyStepStart;
    int _verifyActiveSlot;
    int _verifyPanActive;
    CGPoint _verifyPanLast;
    CGPoint _verifyPanStart;
    CGPoint _verifyPanDelta;
#endif
}

- (instancetype)initWithWindow:(SDL_Window *)sdlWindow host:(UIView *)hostView {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _sdlWindow = sdlWindow;
    _sdlHost = hostView;
    _windowID = SDL_GetWindowID(sdlWindow);
    self.multipleTouchEnabled = YES;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    _trackpadMode = [ud objectForKey:kTrackpadKey] ? [ud boolForKey:kTrackpadKey] : YES;
    float envLook = rt_ios_env_float("P2_TOUCH_LOOK", 1.0f, 0.2f);
    _lookSpeed = getenv("P2_TOUCH_LOOK") ? envLook : ([ud objectForKey:kLookSpeedKey] ? [ud floatForKey:kLookSpeedKey] : 1.0f);
    if (!(_lookSpeed >= 0.3f && _lookSpeed <= 3.5f)) _lookSpeed = 1.0f;

    const char *envVis = getenv("P2_TOUCH_CONTROLS");
    if (envVis && !strcmp(envVis, "1")) _visMode = 1;
    else if (envVis && !strcmp(envVis, "0")) _visMode = 2;
    else _visMode = [ud objectForKey:kVisModeKey] ? [ud integerForKey:kVisModeKey] : 0;

    NSString *savedGear = [ud stringForKey:kGearPositionKey];
    if (savedGear.length) {
        _gearNormPos = CGPointFromString(savedGear);
        _gearMoved = YES;
    }

    p2_haptics_init();
    _isL4D2 = (rt_ios_current_game()->layout == RT_IOS_LAYOUT_L4D2);
    rt_ios_gyro_start(rt_ios_current_game()->layout == RT_IOS_LAYOUT_HL2 || _isL4D2);
    p2_gyro_set_body_view((__bridge void *)self);
    if (_isL4D2) {
        l4d2_lan_start_background_discovery();
    }

    // 1. Unified flat skin (handles both translucent landscape overlay & matte Duo DS deck)
    _skin = [[P2ApertureDSSkin alloc] init];
    [_skin attachToLayer:self.layer];

    // 2. Movable top-center flat Settings gear button
    _menuButton = [P2MenuButton buttonWithType:UIButtonTypeCustom];
    _menuButton.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.13 alpha:0.78];
    _menuButton.tintColor = [UIColor colorWithWhite:0.94 alpha:0.94];
    _menuButton.layer.borderWidth = 1.25;
    _menuButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    _menuButton.accessibilityLabel = _isL4D2 ? @"Left 4 Dead 2 Settings" : @"Portal 2 Settings";
    [_menuButton addTarget:self action:@selector(openSettings) forControlEvents:UIControlEventTouchUpInside];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragGear:)];
    [_menuButton addGestureRecognizer:pan];
    [self addSubview:_menuButton];

    // 2b. Floating SQUAD button visible on L4D2 main menu in Landscape so friends can 1-tap Host/Join immediately
    if (_isL4D2) {
        _menuSquadButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _menuSquadButton.backgroundColor = [UIColor colorWithRed:0.09 green:0.14 blue:0.11 alpha:0.86];
        _menuSquadButton.tintColor = [UIColor colorWithRed:0.22 green:0.92 blue:0.52 alpha:1.0];
        _menuSquadButton.layer.borderWidth = 1.3;
        _menuSquadButton.layer.borderColor = [UIColor colorWithRed:0.16 green:0.82 blue:0.44 alpha:0.85].CGColor;
        _menuSquadButton.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
        [_menuSquadButton setTitle:@"  SQUAD" forState:UIControlStateNormal];
        [_menuSquadButton setImage:[UIImage systemImageNamed:@"person.3.fill"
                                           withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold]]
                          forState:UIControlStateNormal];
        [_menuSquadButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        _menuSquadButton.accessibilityLabel = @"Local Multiplayer Squad";
        [_menuSquadButton addTarget:self action:@selector(openSquadSheet) forControlEvents:UIControlEventTouchUpInside];
        _menuSquadButton.hidden = YES;
        [self addSubview:_menuSquadButton];
    }

    // Sync Game Instructor preference (default OFF on iOS touch controls).
    BOOL initInstructor = getenv("P2_GAME_INSTRUCTOR")
        ? (rt_ios_env_flag("P2_GAME_INSTRUCTOR", 0) != 0)
        : ([ud objectForKey:kInstructorKey] ? [ud boolForKey:kInstructorKey] : NO);
    rt_ios_set_game_instructor(initInstructor ? 1 : 0);

    // 3. Independent FPS + renderer HUD pill (off by default on clean installs)
    BOOL initFPS = rt_ios_env_flag("P2_SHOW_FPS", 0) != 0;
    _fpsOverlay = [[P2FPSOverlay alloc] initWithFrameCounter:^uint64_t {
        return (uint64_t)atomic_load(&rt_ios_frames);
    } metalCheck:^BOOL {
        return atomic_load(&rt_ios_metal_active) != 0;
    } initiallyVisible:initFPS];
    [self addSubview:_fpsOverlay];

    // 4. Controller / keyboard auto-hide observers
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification,
                                      GCKeyboardDidConnectNotification, GCKeyboardDidDisconnectNotification]) {
        [nc addObserver:self selector:@selector(devicesChanged) name:name object:nil];
    }
    [nc addObserver:self selector:@selector(releaseAll)
               name:UIApplicationWillResignActiveNotification object:nil];
    [self devicesChanged];

    // Schedule 60 Hz tick on NSRunLoopCommonModes so it always runs alongside SDL & sheets.
    __weak P2ApertureGamepadView *weakSelf = self;
    _tick = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf step];
    }];
    [NSRunLoop.mainRunLoop addTimer:_tick forMode:NSRunLoopCommonModes];
    return self;
}

- (void)dealloc {
    [_tick invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)useDeckStyle {
    return _currentLayout.separated || _currentLayout.onTV;
}

- (BOOL)effectiveControlsHidden {
    // Never leave the Duo DS / TV controller deck blank.
    if ([self useDeckStyle]) return NO;
    if (_visMode == 2) return YES;
    if (_visMode == 1) return NO;
    return _hardwareConnected && !_userRevealedOverHardware;
}

- (void)devicesChanged {
#if TARGET_OS_SIMULATOR
    // Ignore Simulator's host Mac keyboard and virtual controllers so touch controls stay testable.
    _physicalPad = NO;
    BOOL any = NO;
#else
    BOOL gamepad = NO;
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad != nil && !c.isSnapshot) gamepad = YES;
    }
    _physicalPad = gamepad && SDL_GetHintBoolean(SDL_HINT_JOYSTICK_MFI, SDL_TRUE);
    BOOL any = gamepad || (GCKeyboard.coalescedKeyboard != nil);
#endif
    if (any != _hardwareConnected) {
        _hardwareConnected = any;
        if (any) {
            _userRevealedOverHardware = NO;
            [self releaseAll];
        }
        [self setNeedsLayout];
    }
}

- (void)openSettings {
    p2_haptics_click(0.45f);
    p2_savestates_dismiss();
    [self releaseAll];
    UIViewController *presenter = p2_scene_overlay_vc() ?: self.window.rootViewController;
    p2_settings_present(presenter);
}

- (void)openSquadSheet {
    p2_haptics_click(0.48f);
    p2_savestates_dismiss();
    [self releaseAll];
    UIViewController *presenter = p2_scene_overlay_vc() ?: self.window.rootViewController;
    l4d2_lan_present(presenter);
}

// ---- Movable gear button geometry & drag ----

- (CGRect)gearSafeArea {
    CGRect b = self.bounds;
    UIEdgeInsets sa = self.safeAreaInsets;
    CGRect safe = UIEdgeInsetsInsetRect(b, sa);
    if ([self useDeckStyle]) {
        CGRect inter = CGRectIntersection(_currentLayout.controls, safe);
        if (!CGRectIsEmpty(inter)) return inter;
        return _currentLayout.controls;
    }
    return safe;
}

- (CGPoint)defaultGearCenter {
    if (!CGRectIsEmpty(_geom.gearRect)) {
        return CGPointMake(CGRectGetMidX(_geom.gearRect), CGRectGetMidY(_geom.gearRect));
    }
    CGRect s = self.gearSafeArea;
    CGFloat u = MAX(_geom.unit, 0.55);
    return CGPointMake(CGRectGetMidX(s), CGRectGetMinY(s) + MAX(H_TRIG_Y * u, 20.0));
}

- (CGRect)gearTravelArea {
    CGRect s = self.gearSafeArea;
    if (CGRectIsEmpty(s)) return CGRectZero;
    CGFloat margin = H_MENU_R * MAX(_geom.unit, 0.55) + 4.0;
    return CGRectInset(s, MIN(margin, s.size.width * 0.4), MIN(margin, s.size.height * 0.4));
}

- (BOOL)gearPositionFree:(CGPoint)p {
    if (self.effectiveControlsHidden) return YES;
    P2FlatSkinGeometry g = _geom;
    CGFloat hr = MAX(H_MENU_R * g.unit * 1.4, 22.0);
    if (pt_dist(p, g.moveCenter) <= g.moveRingR + hr) return NO;
    if (pt_dist(p, g.faceCenter) <= g.faceGap + g.faceR + hr * 0.7) return NO;
    CGRect rects[4] = { g.blueRect, g.orangeRect, g.saveRect, g.pauseRect };
    for (int i = 0; i < 4; i++) {
        if (rect_dist(p, rects[i]) <= hr * 0.85) return NO;
    }
    return YES;
}

- (CGPoint)resolvedGearCenter {
    CGRect area = [self gearTravelArea];
    if (_gearMoved && !CGRectIsEmpty(area)) {
        CGPoint p = CGPointMake(area.origin.x + _gearNormPos.x * area.size.width,
                                area.origin.y + _gearNormPos.y * area.size.height);
        if ([self gearPositionFree:p]) return p;
    }
    return [self defaultGearCenter];
}

- (void)dragGear:(UIPanGestureRecognizer *)pan {
    UIGestureRecognizerState st = pan.state;
    _gearDragging = (st == UIGestureRecognizerStateBegan || st == UIGestureRecognizerStateChanged);
    CGRect area = [self gearTravelArea];
    if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed || CGRectIsEmpty(area)) {
        _menuButton.center = [self resolvedGearCenter];
        return;
    }
    CGPoint delta = [pan translationInView:self];
    [pan setTranslation:CGPointZero inView:self];
    CGPoint target = CGPointMake(MIN(CGRectGetMaxX(area), MAX(CGRectGetMinX(area), _menuButton.center.x + delta.x)),
                                 MIN(CGRectGetMaxY(area), MAX(CGRectGetMinY(area), _menuButton.center.y + delta.y)));
    if (_gearDragging) {
        _menuButton.center = target;
        return;
    }
    if (st == UIGestureRecognizerStateEnded) {
        CGFloat snapR = MAX(H_MENU_R * _geom.unit * 1.3, 24.0);
        if (pt_dist(target, [self defaultGearCenter]) <= snapR) {
            _gearMoved = NO;
            [NSUserDefaults.standardUserDefaults removeObjectForKey:kGearPositionKey];
        } else if ([self gearPositionFree:target]) {
            _gearNormPos = CGPointMake((target.x - area.origin.x) / MAX(area.size.width, 1.0),
                                       (target.y - area.origin.y) / MAX(area.size.height, 1.0));
            _gearMoved = YES;
            [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(_gearNormPos) forKey:kGearPositionKey];
        }
        _menuButton.center = [self resolvedGearCenter];
    }
}

// ---- Geometry computation ----

- (P2FlatSkinGeometry)computeGeometryForLayout:(P2Layout)layout {
    CGRect b = self.bounds;
    UIEdgeInsets sa = self.safeAreaInsets;

    BOOL ds = layout.separated || layout.onTV;
    CGFloat leftInset = 0.0, rightInset = 0.0;
    if (!layout.topSafeOnly) {
        if (ds) {
            CGFloat side = MAX(sa.left, sa.right);
            leftInset = side;
            rightInset = side;
        } else {
            // Keep corner-anchored triggers/stick flush to the edges like nxnative/halo-ce-up;
            // the folded Duo punch-hole & Dynamic Island sit mid-height between top triggers and bottom stick.
            CGFloat side = MIN(MAX(sa.left, sa.right) * 0.5, 22.0);
            side = MAX(side, (rt_ios_is_iphone_duo() && sa.bottom > 0) ? 20.0 : 14.0);
            leftInset = side;
            rightInset = side;
        }
    }
    CGFloat topInset = layout.separated ? 0.0 : MAX(sa.top, rt_ios_is_iphone_duo() ? 12.0 : 6.0);
    CGFloat bottomInset = ds ? MAX(sa.bottom, 6.0) : MAX(sa.bottom * 0.4, 6.0);

    CGRect safeBounds = UIEdgeInsetsInsetRect(b, UIEdgeInsetsMake(topInset, leftInset, bottomInset, rightInset));
    CGRect safe = CGRectIntersection(layout.controls, safeBounds);
    if (CGRectIsEmpty(safe) || safe.size.width < 120.0 || safe.size.height < 80.0) safe = layout.controls;

    // Cap upper scale cleanly at 1.12 so controls stay crisp & refined on unfolded 951pt display;
    // keep generous breathing room and negative space on the Duo DS deck just like Portal 2.
    CGFloat u = (ds && _isL4D2)
        ? MIN(MIN(safe.size.height / 405.0, safe.size.width / 645.0), 1.12)
        : MIN(MIN(safe.size.height / 430.0, safe.size.width / 700.0), 1.12);
    u = MAX(u, 0.48);

    CGFloat minX = CGRectGetMinX(safe);
    CGFloat maxX = CGRectGetMaxX(safe);
    CGFloat minY = CGRectGetMinY(safe);
    CGFloat maxY = CGRectGetMaxY(safe);
    CGFloat midX = CGRectGetMidX(safe);

    P2FlatSkinGeometry g;
    memset(&g, 0, sizeof(g));
    g.isDeck = ds;
    g.isL4D2 = _isL4D2;
    g.unit = u;
    g.bounds = b;
    CGFloat deckTop = layout.onTV ? b.origin.y : MIN(layout.foldTop, layout.controls.origin.y);
    g.deckRect = CGRectMake(b.origin.x, deckTop, b.size.width, CGRectGetMaxY(b) - deckTop);
    g.controlsRect = layout.controls;
    g.foldLineY = layout.onTV ? b.origin.y : layout.foldTop;

    // Bottom-left dynamic analog walk stick
    g.moveRingR  = H_STICK_R * u;
    g.moveKnobR  = H_KNOB_R * u;
    g.moveCenter = CGPointMake(minX + H_STICK_X * u, maxY - H_PAD_Y * u);

    // Bottom-right Portal 2 action diamond (Jump / Use / Crouch / Zoom)
    g.faceGap    = H_FACE_GAP * u;
    g.faceR      = H_FACE_R * u;
    g.faceCenter = CGPointMake(maxX - H_FACE_X * u, maxY - H_PAD_Y * u);

    // Floating swipe-to-look reticle
    g.lookRingR  = H_LOOK_R * u;
    g.lookKnobR  = H_LOOK_KNOB_R * u;
    g.lookCenter = CGPointMake(midX + safe.size.width * 0.22, CGRectGetMidY(safe));

    // Top row: BLUE (left shoulder) · SAVE · Gear · PAUSE (center) · ORANGE (right shoulder)
    CGFloat rowY  = minY + MAX(H_TRIG_Y * u, ds ? 24.0 : 20.0);
    CGFloat trigW = 98.0 * u, trigH = 36.0 * u;
    CGFloat blueMinX   = minX + 6.0 * u;
    CGFloat orangeMaxX = maxX - 6.0 * u;
    // On folded iPhone Duo cover, the camera dot sits in the top-left (or top-right) corner;
    // nudge only the affected corner trigger clear of the dot without squishing the analog stick.
    if (!ds && sa.left > 50.0)  blueMinX   = MAX(blueMinX,   sa.left - 8.0);
    if (!ds && sa.right > 50.0) orangeMaxX = MIN(orangeMaxX, CGRectGetMaxX(b) - (sa.right - 8.0));

    g.blueRect   = CGRectMake(blueMinX,              rowY - trigH * 0.5, trigW, trigH);
    g.orangeRect = CGRectMake(orangeMaxX - trigW,    rowY - trigH * 0.5, trigW, trigH);

    CGFloat pillW = (_isL4D2 ? 66.0 : 58.0) * u, pillH = 28.0 * u;
    CGFloat mr    = MAX(H_MENU_R * u, 16.0);
    CGFloat pillDx = MAX((_isL4D2 ? 62.0 : H_PILL_DX) * u, mr + pillW * 0.5 + 8.0);
    g.saveRect  = CGRectMake(midX - pillDx - pillW * 0.5, rowY - pillH * 0.5, pillW, pillH);
    g.pauseRect = CGRectMake(midX + pillDx - pillW * 0.5, rowY - pillH * 0.5, pillW, pillH);
    g.gearRect  = CGRectMake(midX - mr, rowY - mr, mr * 2.0, mr * 2.0);

    // L4D2 tactical weapon & utility strip (Slots 1-5 + Flashlight):
    // centered cleanly between left stick & right action diamond when wide, or docked
    // comfortably below the thumbstick/diamond rail on narrow DS decks so it NEVER vanishes.
    if (_isL4D2) {
        CGFloat leftClear  = g.moveCenter.x + g.moveRingR + 10.0 * u;
        CGFloat rightClear = g.faceCenter.x - (g.faceGap + g.faceR) - 10.0 * u;
        CGFloat availW = rightClear - leftClear;
        CGFloat gap = 6.0 * u;
        if (availW >= 164.0) {
            CGFloat slotW = MIN(38.0 * u, MAX(24.0, (availW - gap * 5.0) / 6.0));
            CGFloat slotH = MIN(30.0 * u, MAX(26.0, 28.0 * u));
            CGFloat totalW = slotW * 6.0 + gap * 5.0;
            CGFloat sx = midX - totalW * 0.5;
            CGFloat sy = ds ? (maxY - slotH - 14.0 * u) : (maxY - slotH - 8.0 * u);
            for (int s = 0; s < 6; s++) {
                g.slotRects[s] = CGRectMake(sx + (CGFloat)s * (slotW + gap), sy, slotW, slotH);
            }
        } else if (ds) {
            // Narrow Duo DS deck: lift stick & diamond slightly and float a clean 6-slot strip below them.
            CGFloat slotW = MIN(40.0 * u, (safe.size.width - 52.0 - gap * 5.0) / 6.0);
            CGFloat slotH = MAX(26.0, MIN(30.0 * u, 28.0));
            CGFloat totalW = slotW * 6.0 + gap * 5.0;
            CGFloat sx = midX - totalW * 0.5;
            CGFloat sy = maxY - slotH - 10.0;
            // Ensure stick & diamond clear the loadout strip with comfortable air.
            CGFloat minPadBottom = sy - 16.0;
            CGFloat stickBottom = g.moveCenter.y + g.moveRingR;
            CGFloat faceBottom = g.faceCenter.y + g.faceGap + g.faceR;
            CGFloat lift = MAX(0.0, MAX(stickBottom, faceBottom) - minPadBottom);
            if (lift > 0.0) {
                g.moveCenter.y -= lift;
                g.faceCenter.y -= lift;
            }
            for (int s = 0; s < 6; s++) {
                g.slotRects[s] = CGRectMake(sx + (CGFloat)s * (slotW + gap), sy, slotW, slotH);
            }
        }
    }

    g.hideControls = self.effectiveControlsHidden || (!ds && _menuVisible);
    g.crouchLatched = _crouchLatched;
    g.flashlightOn = _flashlightOn;
    g.squadHosting = _squadHosting;
    g.squadNearbyCount = _squadNearbyCount;
    return g;
}

- (void)rehost {
    UIView *target = p2_scene_overlay_view() ?: _sdlHost;
    if (!target) return;
    if (self.superview != target) {
        [target addSubview:self];
    }
    P2Layout next = p2_scene_current_layout();
    if (CGRectIsEmpty(next.controls)) {
        next = (P2Layout){ target.bounds, target.bounds, NO, NO, NO, NO, 0 };
    }
    BOOL splitChanged = (next.separated != _currentLayout.separated) || (next.onTV != _currentLayout.onTV);
    _currentLayout = next;
    if (splitChanged) [self releaseAll];
    if (!CGRectEqualToRect(self.frame, target.bounds)) {
        self.frame = target.bounds;
    }
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (CGRectIsEmpty(self.bounds)) return;
    CGFloat scale = MAX(self.window.screen.scale ?: UIScreen.mainScreen.scale, 1.0);
    P2FlatSkinGeometry g = [self computeGeometryForLayout:_currentLayout];
    _geom = g;

    BOOL showSkin = g.isDeck || !_menuVisible;
    [_skin configureActive:showSkin geometry:g scale:scale];

    // Flat top-center movable Gear button
    CGFloat u = g.unit;
    CGFloat mr = MAX(H_MENU_R * u, 16.0);
    _menuButton.bounds = CGRectMake(0, 0, mr * 2.0, mr * 2.0);
    _menuButton.layer.cornerRadius = mr;
    _menuButton.backgroundColor = g.isDeck
        ? (g.isL4D2 ? [UIColor colorWithRed:0.102 green:0.114 blue:0.108 alpha:1.0]
                    : [UIColor colorWithRed:0.13 green:0.15 blue:0.19 alpha:1.0])
        : (g.isL4D2 ? [UIColor colorWithRed:0.048 green:0.056 blue:0.052 alpha:0.42]
                    : [UIColor colorWithRed:0.055 green:0.070 blue:0.095 alpha:0.46]);
    _menuButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(g.isDeck ? (g.isL4D2 ? 0.18 : 0.22) : 0.30)].CGColor;
    UIImageSymbolConfiguration *symCfg =
        [UIImageSymbolConfiguration configurationWithPointSize:MAX(13.5 * u, 13.0) weight:UIImageSymbolWeightMedium];
    [_menuButton setImage:[UIImage systemImageNamed:@"gearshape.fill" withConfiguration:symCfg]
                 forState:UIControlStateNormal];
    if (!_gearDragging) {
        _menuButton.center = [self resolvedGearCenter];
    }

    // Floating SQUAD quick-launch button in Landscape menus (hidden when full deck/overlay is active)
    if (_menuSquadButton) {
        BOOL showMenuSquad = !g.isDeck && _menuVisible && !_settingsOpen;
        _menuSquadButton.hidden = !showMenuSquad;
        if (showMenuSquad) {
            NSString *title = _squadHosting ? @"  HOSTING"
                : (_squadNearbyCount > 0 ? [NSString stringWithFormat:@"  LAN · %d", _squadNearbyCount] : @"  SQUAD");
            [_menuSquadButton setTitle:title forState:UIControlStateNormal];
            CGFloat sw = _squadHosting ? 104.0 : 92.0;
            CGFloat sh = 30.0;
            CGPoint gc = _menuButton.center;
            _menuSquadButton.frame = CGRectMake(gc.x - mr - 10.0 - sw, gc.y - sh * 0.5, sw, sh);
            _menuSquadButton.layer.cornerRadius = sh * 0.5;
            [self bringSubviewToFront:_menuSquadButton];
        }
    }

    // Guaranteed non-overlapping FPS badge placement
    UIEdgeInsets sa = self.safeAreaInsets;
    CGFloat fpsW = 78.0, fpsH = 22.0;
    CGRect fpsFrame;
    if (_currentLayout.separated) {
        CGFloat gx = MAX(CGRectGetMinX(_currentLayout.game), sa.left) + 10.0;
        CGFloat gy = MAX(CGRectGetMinY(_currentLayout.game), sa.top) + 6.0;
        fpsFrame = CGRectMake(gx, gy, fpsW, fpsH);
    } else if (!_currentLayout.onTV && (_menuVisible || self.effectiveControlsHidden)) {
        fpsFrame = CGRectMake(MAX(sa.left, 16.0) + 8.0, MAX(sa.top, 10.0) + 4.0, fpsW, fpsH);
    } else {
        CGFloat x = CGRectGetMaxX(g.blueRect) + 8.0;
        CGFloat y = CGRectGetMidY(g.blueRect) - fpsH * 0.5;
        if (x + fpsW > CGRectGetMinX(g.saveRect) - 6.0) {
            x = CGRectGetMinX(g.blueRect);
            y = CGRectGetMaxY(g.blueRect) + 8.0;
        }
        fpsFrame = CGRectMake(x, y, fpsW, fpsH);
    }
    [_fpsOverlay placeWithFrame:fpsFrame];
    [self bringSubviewToFront:_fpsOverlay];
    [self bringSubviewToFront:_menuButton];

    [self applyInputStateWithHaptics:NO];
}

// ---- Hit-testing: let Portal 2 menus receive direct taps cleanly! ----

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    CGPoint gp = [self convertPoint:point toView:_menuButton];
    if (!_menuButton.hidden && CGRectContainsPoint(CGRectInset(_menuButton.bounds, -10.0, -10.0), gp)) {
        return _menuButton;
    }
    if (_menuSquadButton && !_menuSquadButton.hidden) {
        CGPoint sp = [self convertPoint:point toView:_menuSquadButton];
        if (CGRectContainsPoint(CGRectInset(_menuSquadButton.bounds, -8.0, -8.0), sp)) {
            return _menuSquadButton;
        }
    }
    CGPoint fp = [self convertPoint:point toView:_fpsOverlay];
    if (!_fpsOverlay.hidden && CGRectContainsPoint(_fpsOverlay.bounds, fp)) {
        return _fpsOverlay;
    }
    if (_settingsOpen) return nil;

    // DS split: upper game half passes straight through to SDL for direct menu touches;
    // lower flat deck claims touches inside deckRect.
    if (_currentLayout.separated) {
        return CGRectContainsPoint(_geom.deckRect, point) ? self : nil;
    }
    if (_currentLayout.onTV) return self;

    // Landscape overlay: during menus / pause / loading pass taps straight to SDL.
    if (_menuVisible) return nil;

    // If hidden by hardware controller in Auto mode, intercept tap to reveal virtual pad cleanly.
    if (_visMode == 2) return nil;
    return [super hitTest:point withEvent:event];
}

// ---- SDL event pushing ----

- (void)pushSDL:(SDL_Event *)e {
    switch (e->type) {
        case SDL_KEYDOWN: case SDL_KEYUP: e->key.windowID = _windowID; break;
        case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP: e->button.windowID = _windowID; break;
        case SDL_MOUSEMOTION: e->motion.windowID = _windowID; break;
        case SDL_MOUSEWHEEL: e->wheel.windowID = _windowID; break;
        default: break;
    }
    SDL_PushEvent(e);
}

- (void)sendKey:(SDL_Scancode)code down:(BOOL)down {
    SDL_Event e = {0};
    e.type = down ? SDL_KEYDOWN : SDL_KEYUP;
    e.key.state = down ? SDL_PRESSED : SDL_RELEASED;
    e.key.keysym.scancode = code;
    e.key.keysym.sym = SDL_GetKeyFromScancode(code);
    [self pushSDL:&e];
}

- (void)sendMouseButton:(Uint8)button down:(BOOL)down {
    if (_menuVisible && down) return; // Never misfire portal clicks into Portal 2 menus.
    int w = 0, h = 0;
    SDL_GetWindowSize(_sdlWindow, &w, &h);
    SDL_Event e = {0};
    e.type = down ? SDL_MOUSEBUTTONDOWN : SDL_MOUSEBUTTONUP;
    e.button.button = button;
    e.button.state = down ? SDL_PRESSED : SDL_RELEASED;
    e.button.clicks = 1;
    e.button.x = w / 2;
    e.button.y = h / 2;
    [self pushSDL:&e];
}

- (void)tapKey:(SDL_Scancode)code {
    if (_heldKey.active) [self sendKey:(SDL_Scancode)_heldKey.code down:NO];
    [self sendKey:code down:YES];
    held_begin(&_heldKey, code);
}

- (void)lookByX:(float)x y:(float)y {
    _lookCarry[0] += x;
    _lookCarry[1] += y;
    int dx = (int)_lookCarry[0];
    int dy = (int)_lookCarry[1];
    _lookCarry[0] -= (float)dx;
    _lookCarry[1] -= (float)dy;
    if (!dx && !dy) return;
    SDL_Event e = {0};
    e.type = SDL_MOUSEMOTION;
    e.motion.xrel = dx;
    e.motion.yrel = dy;
    [self pushSDL:&e];
}

- (void)setWASD:(const BOOL *)wanted {
    static const SDL_Scancode codes[4] = {SDL_SCANCODE_W, SDL_SCANCODE_A, SDL_SCANCODE_S, SDL_SCANCODE_D};
    for (int i = 0; i < 4; ++i) {
        if (wanted[i] != _wasd[i]) {
            _wasd[i] = wanted[i];
            [self sendKey:codes[i] down:wanted[i]];
        }
    }
}

- (void)syncVirtualPad {
    if (rt_ios_touch_test_wasd()) _vpadRefused = YES;
    BOOL wanted = !_physicalPad && !_vpadRefused && SDL_WasInit(SDL_INIT_GAMECONTROLLER);
    if (wanted && !_vpad) {
        if (!(_vpad = create_virtual_pad())) _vpadRefused = YES;
        rt_ios_move_response_linear(_vpad != NULL);
        _vpadAxes[0] = _vpadAxes[1] = 0;
    } else if (!wanted && _vpad) {
        remove_virtual_pad(_vpad);
        _vpad = NULL;
        rt_ios_move_response_linear(0);
    }
}

- (void)sendWalkX:(CGFloat)x y:(CGFloat)y {
    BOOL wanted[4] = {NO, NO, NO, NO};
    if (hypot(x, y) >= 0.18) {
        CGFloat angle = atan2(y, x);
        wanted[0] = angle > M_PI / 8.0 && angle < M_PI - M_PI / 8.0;
        wanted[2] = angle < -M_PI / 8.0 && angle > -M_PI + M_PI / 8.0;
        wanted[3] = fabs(angle) < 3.0 * M_PI / 8.0;
        wanted[1] = fabs(angle) > 5.0 * M_PI / 8.0;
    }
    if (_vpad) {
        CGFloat d = fmin(1.0, hypot(x, y));
        CGFloat m = d > 0.0 ? (kMinWalk + (1.0 - kMinWalk) * d) / d : 0.0;
        int resp = rt_ios_move_response();
        Sint16 v[2] = {encode_walk_axis(x * m, resp), encode_walk_axis(-y * m, resp)};
        for (int i = 0; i < 2; ++i) {
            if (v[i] != _vpadAxes[i]) {
                _vpadAxes[i] = v[i];
                SDL_JoystickSetVirtualAxis(_vpad, i, v[i]);
            }
        }
        memset(wanted, 0, sizeof(wanted));
    }
    [self setWASD:wanted];
}

// ---- Multi-touch classification ----

- (BOOL)hasActiveRole:(P2TouchRole)role {
    for (int i = 0; i < _slotCount; i++) if (_slots[i].role == role) return YES;
    return NO;
}

- (CGPoint)clampedMoveCenterForPoint:(CGPoint)p {
    P2FlatSkinGeometry g = _geom;
    CGPoint home = g.moveCenter;
    CGFloat R = g.moveRingR;
    CGFloat maxDrift = R * H_STICK_DRIFT;
    CGFloat dx = p.x - home.x, dy = p.y - home.y, d = hypot(dx, dy);
    if (d > maxDrift && d > 0.001) { dx *= maxDrift / d; dy *= maxDrift / d; }
    CGPoint c = CGPointMake(home.x + dx, home.y + dy);
    CGRect lim = CGRectInset(g.controlsRect, R * 0.45, R * 0.45);
    if (!CGRectIsEmpty(lim)) {
        c.x = MIN(MAX(c.x, CGRectGetMinX(lim)), CGRectGetMaxX(lim));
        c.y = MIN(MAX(c.y, CGRectGetMinY(lim)), CGRectGetMaxY(lim));
    }
    return c;
}

static uint32_t face_mask_for_point(P2FlatSkinGeometry g, CGPoint p) {
    CGPoint pos[4] = {
        CGPointMake(g.faceCenter.x, g.faceCenter.y + g.faceGap), // JUMP
        CGPointMake(g.faceCenter.x + g.faceGap, g.faceCenter.y), // CROUCH
        CGPointMake(g.faceCenter.x - g.faceGap, g.faceCenter.y), // USE
        CGPointMake(g.faceCenter.x, g.faceCenter.y - g.faceGap), // ZOOM
    };
    uint32_t m = 0;
    CGFloat hitR = MAX(g.faceR * 1.25, 22.0);
    for (int i = 0; i < 4; i++) {
        if (pt_dist(p, pos[i]) <= hitR) m |= (1u << i);
    }
    if (m) return m;
    int best = -1;
    CGFloat bestD = g.faceR * 1.55;
    for (int i = 0; i < 4; i++) {
        CGFloat d = pt_dist(p, pos[i]);
        if (d < bestD) { bestD = d; best = i; }
    }
    return best >= 0 ? (1u << best) : 0u;
}

- (void)assignRoleForSlot:(P2TouchSlot *)slot {
    P2FlatSkinGeometry g = _geom;
    CGPoint p = slot->point;
    slot->buttonIndex = -1;

    CGFloat pad = MAX(8.0 * g.unit, 8.0);
    CGRect pills[4] = { g.blueRect, g.orangeRect, g.saveRect, g.pauseRect };
    int ids[4] = { P2_BTN_BLUE, P2_BTN_ORANGE, P2_BTN_SAVE, P2_BTN_PAUSE };
    for (int i = 0; i < 4; i++) {
        if (CGRectContainsPoint(CGRectInset(pills[i], -pad, -pad), p)) {
            slot->role = P2TouchButton;
            slot->buttonIndex = ids[i];
            return;
        }
    }
    if (g.isL4D2) {
        CGFloat spad = MAX(4.0 * g.unit, 4.0);
        for (int s = 0; s < 6; s++) {
            if (!CGRectIsEmpty(g.slotRects[s]) &&
                CGRectContainsPoint(CGRectInset(g.slotRects[s], -spad, -spad), p)) {
                slot->role = P2TouchButton;
                slot->buttonIndex = P2_BTN_SLOT1 + s;
                return;
            }
        }
    }

    CGFloat best = 1.0;
    P2TouchRole chosen = P2TouchNone;

    // On Duo DS L4D2 deck, the open upper-center and center negative space drives Swipe-to-Look
    // aiming (including left of midline) so swiping across the open deck never hijacks the left stick.
    if (g.isDeck && g.isL4D2 && ![self hasActiveRole:P2TouchLookSwipe]) {
        CGFloat padTop = CGRectGetMaxY(g.blueRect) + 8.0;
        CGFloat upperBot = MIN(g.moveCenter.y - g.moveRingR, g.faceCenter.y - (g.faceGap + g.faceR)) - 8.0;
        if (upperBot - padTop >= 28.0) {
            CGFloat padW = MIN(g.deckRect.size.width - 36.0, MAX(g.deckRect.size.width * 0.72, 220.0));
            CGFloat midX = CGRectGetMidX(g.deckRect);
            CGRect upperR = CGRectMake(midX - padW * 0.5, padTop, padW, upperBot - padTop);
            if (CGRectContainsPoint(upperR, p)) {
                slot->role = P2TouchLookSwipe;
                slot->origin = p;
                return;
            }
        }
        CGFloat centerLeft  = g.moveCenter.x + g.moveRingR + 12.0;
        CGFloat centerRight = g.faceCenter.x - (g.faceGap + g.faceR) - 12.0;
        CGFloat centerBot   = !CGRectIsEmpty(g.slotRects[0]) ? (CGRectGetMinY(g.slotRects[0]) - 8.0) : CGRectGetMaxY(g.deckRect);
        if (centerRight - centerLeft >= 60.0 && centerBot - padTop >= 40.0) {
            CGRect centerR = CGRectMake(centerLeft, padTop, centerRight - centerLeft, centerBot - padTop);
            if (CGRectContainsPoint(centerR, p)) {
                slot->role = P2TouchLookSwipe;
                slot->origin = p;
                return;
            }
        }
    }

    CGFloat fNorm = pt_dist(p, g.faceCenter) / (g.faceGap + MAX(g.faceR * 1.55, 22.0));
    if (fNorm <= best) { best = fNorm; chosen = P2TouchFace; }

    if (![self hasActiveRole:P2TouchMoveStick]) {
        CGFloat mNorm = pt_dist(p, g.moveCenter) / MAX(g.moveRingR * H_STICK_GRAB, 22.0);
        if (mNorm < best) { best = mNorm; chosen = P2TouchMoveStick; }
    }

    // Open right half drives Swipe-to-Look aiming
    if (chosen == P2TouchNone && ![self hasActiveRole:P2TouchLookSwipe] &&
        p.x >= CGRectGetMidX(g.controlsRect) && p.y >= CGRectGetMinY(g.controlsRect)) {
        chosen = P2TouchLookSwipe;
    }
    // Open left half drives the dynamic Move stick
    if (chosen == P2TouchNone && ![self hasActiveRole:P2TouchMoveStick] &&
        p.x < CGRectGetMidX(g.controlsRect) && p.y >= CGRectGetMinY(g.controlsRect)) {
        chosen = P2TouchMoveStick;
    }

    slot->role = chosen;
    if (chosen == P2TouchMoveStick) slot->origin = [self clampedMoveCenterForPoint:p];
    else if (chosen == P2TouchLookSwipe) slot->origin = p;
}

- (void)handleButtonEdge:(int)btn down:(BOOL)down haptics:(BOOL)haptics {
    switch (btn) {
        case P2_BTN_BLUE:
            if (_isL4D2) {
                // Left shoulder = SHOVE / secondary attack (+attack2)
                [self sendMouseButton:SDL_BUTTON_RIGHT down:down];
                if (down && haptics) p2_haptics_fire_orange();
            } else {
                [self sendMouseButton:SDL_BUTTON_LEFT down:down];
                if (down && haptics) p2_haptics_fire_blue();
            }
            break;
        case P2_BTN_ORANGE:
            if (_isL4D2) {
                // Right shoulder = FIRE / melee swing (+attack)
                [self sendMouseButton:SDL_BUTTON_LEFT down:down];
                if (down && haptics) p2_haptics_fire_blue();
            } else {
                [self sendMouseButton:SDL_BUTTON_RIGHT down:down];
                if (down && haptics) p2_haptics_fire_orange();
            }
            break;
        case P2_BTN_JUMP:
            [self sendKey:(_menuVisible ? SDL_SCANCODE_RETURN : SDL_SCANCODE_SPACE) down:down];
            if (down && haptics) p2_haptics_click(0.45f);
            break;
        case P2_BTN_USE:
            [self sendKey:SDL_SCANCODE_E down:down];
            if (down && haptics) p2_haptics_click(0.48f);
            break;
        case P2_BTN_CROUCH:
            if (_menuVisible) {
                [self sendKey:SDL_SCANCODE_ESCAPE down:down];
            } else if (down) {
                _crouchHeldByButton = YES;
                _crouchWasLatchedAtDown = _crouchLatched;
                _crouchDownAt = CACurrentMediaTime();
                if (!_crouchLatched) [self sendKey:SDL_SCANCODE_LCTRL down:YES];
            } else {
                _crouchHeldByButton = NO;
                CFTimeInterval heldFor = CACurrentMediaTime() - _crouchDownAt;
                if (heldFor < kCrouchTapMax) {
                    // Quick tap toggles latched crouch cleanly.
                    _crouchLatched = !_crouchWasLatchedAtDown;
                    [self sendKey:SDL_SCANCODE_LCTRL down:_crouchLatched];
                } else {
                    // Long hold acts as momentary crouch and releases cleanly.
                    _crouchLatched = NO;
                    [self sendKey:SDL_SCANCODE_LCTRL down:NO];
                }
            }
            if (down && haptics) p2_haptics_click(0.42f);
            break;
        case P2_BTN_ZOOM:
            if (_isL4D2) {
                [self sendKey:SDL_SCANCODE_R down:down];
                if (down && haptics) p2_haptics_click(0.44f);
            } else {
                [self sendMouseButton:SDL_BUTTON_MIDDLE down:down];
                if (down && haptics) p2_haptics_click(0.38f);
            }
            break;
        case P2_BTN_SAVE:
            if (down) {
                if (haptics) p2_haptics_click(0.45f);
                if (_isL4D2) [self openSquadSheet];
                else p2_savestates_toggle(NO);
            }
            break;
        case P2_BTN_PAUSE:
            [self sendKey:SDL_SCANCODE_ESCAPE down:down];
            if (down && haptics) p2_haptics_click(0.45f);
            break;
        case P2_BTN_SLOT1:
        case P2_BTN_SLOT2:
        case P2_BTN_SLOT3:
        case P2_BTN_SLOT4:
        case P2_BTN_SLOT5: {
            static const SDL_Scancode slotCodes[5] = {
                SDL_SCANCODE_1, SDL_SCANCODE_2, SDL_SCANCODE_3, SDL_SCANCODE_4, SDL_SCANCODE_5
            };
            [self sendKey:slotCodes[btn - P2_BTN_SLOT1] down:down];
            if (down && haptics) p2_haptics_click(0.36f);
            break;
        }
        case P2_BTN_FLASHLIGHT:
            [self sendKey:SDL_SCANCODE_F down:down];
            if (down) {
                _flashlightOn = !_flashlightOn;
                if (haptics) p2_haptics_click(0.38f);
            }
            break;
        default: break;
    }
}

- (void)applyInputStateWithHaptics:(BOOL)haptics {
    uint32_t mask = 0;
    float lx = 0.0f, ly = 0.0f;
    CGPoint moveOrigin = _geom.moveCenter;
    CGPoint moveVis = CGPointZero;
    CGPoint lookOrigin = _geom.lookCenter;
    CGPoint lookVis = CGPointZero;
    BOOL moveHeld = NO, lookHeld = NO;

    for (int i = 0; i < _slotCount; i++) {
        P2TouchSlot *s = &_slots[i];
        switch (s->role) {
            case P2TouchButton:
                if (s->buttonIndex >= 0 && s->buttonIndex < P2_BTN_COUNT) mask |= (1u << s->buttonIndex);
                break;
            case P2TouchFace:
                mask |= face_mask_for_point(_geom, s->point);
                break;
            case P2TouchMoveStick:
                moveHeld = YES;
                moveOrigin = s->origin;
                eval_stick(s->origin, _geom.moveRingR, s->point, H_DEAD, H_FULL, &lx, &ly, &moveVis);
                break;
            case P2TouchLookSwipe: {
                lookHeld = YES;
                lookOrigin = s->origin;
                float rx = 0, ry = 0;
                eval_stick(s->origin, _geom.lookRingR, s->point, 0.05, 0.88, &rx, &ry, &lookVis);
                break;
            }
            default: break;
        }
    }

    // Check button edges against previous frame
    uint32_t changed = mask ^ _lastButtonMask;
    for (int i = 0; i < P2_BTN_COUNT; i++) {
        if ((changed >> i) & 1u) {
            [self handleButtonEdge:i down:(((mask >> i) & 1u) != 0) haptics:haptics];
        }
    }
    _lastButtonMask = mask;

    // Move analog vector (invert Y so up = +1)
    if (_testMove != 0.0) {
        double angle = rt_ios_touch_test_angle();
        [self sendWalkX:_testMove * sin(angle) y:_testMove * cos(angle)];
    } else {
        [self sendWalkX:lx y:-ly];
    }

    CGPoint moveShift = CGPointMake(moveOrigin.x - _geom.moveCenter.x, moveOrigin.y - _geom.moveCenter.y);
    BOOL hidden = self.effectiveControlsHidden || (![self useDeckStyle] && _menuVisible);

    // Never show a floating look joystick/reticle while using Swipe-to-Look (trackball mode);
    // only display it when the user explicitly selects Virtual Stick in Settings.
    [_skin updateButtons:mask
        moveCenterOffset:moveShift
              moveOffset:moveVis
                moveHeld:moveHeld
              lookCenter:lookOrigin
              lookOffset:lookVis
                lookHeld:(lookHeld && !_trackpadMode)
          controlsHidden:hidden
           crouchLatched:_crouchLatched
        saveHoldProgress:0.0
            flashlightOn:_flashlightOn];
    [CATransaction flush];
}

// ---- Per-frame tick (60 Hz on NSRunLoopCommonModes) ----

- (int)orientationSign {
    UIInterfaceOrientation o = self.window.windowScene.interfaceOrientation;
    return o == UIInterfaceOrientationLandscapeLeft ? 1
         : o == UIInterfaceOrientationLandscapeRight ? -1
         : o == UIInterfaceOrientationPortrait ? 2 : 0;
}

- (void)step {
    CFTimeInterval now = CACurrentMediaTime();
    double stepDt = _lastStepAt > 0.0 ? fmin(0.05, fmax(0.001, now - _lastStepAt)) : (1.0 / 60.0);
    _lastStepAt = now;

    BOOL ui = (rt_ios_game_ui_visible() != 0) || rt_ios_app_state() || _settingsOpen;
    if (ui != _menuVisible) {
        _menuVisible = ui;
        if (ui) [self releaseAll];
        [self setNeedsLayout];
    }

    [self syncVirtualPad];
    if (_vpad && rt_ios_move_response() != _vpadResponse) {
        _vpadResponse = rt_ios_move_response();
    }

    // Simulator touch test hooks
    double tx = 0, ty = 0;
    switch (rt_ios_touch_test_click(_menuVisible, &tx, &ty)) {
        case 1: {
            SDL_Event e = {0}; e.type = SDL_MOUSEMOTION; e.motion.x = (Sint32)tx; e.motion.y = (Sint32)ty;
            [self pushSDL:&e]; break;
        }
        case 2: {
            SDL_Event e = {0}; e.type = SDL_MOUSEBUTTONDOWN; e.button.button = SDL_BUTTON_LEFT;
            e.button.state = SDL_PRESSED; e.button.clicks = 1; e.button.x = (Sint32)tx; e.button.y = (Sint32)ty;
            [self pushSDL:&e]; break;
        }
        case 3: {
            SDL_Event e = {0}; e.type = SDL_MOUSEBUTTONUP; e.button.button = SDL_BUTTON_LEFT;
            e.button.state = SDL_RELEASED; e.button.clicks = 1; e.button.x = (Sint32)tx; e.button.y = (Sint32)ty;
            [self pushSDL:&e]; break;
        }
        default: break;
    }
    double move = 0;
    if (rt_ios_touch_test_step(_menuVisible, _vpad != NULL || _vpadRefused, &move)) {
        _testMove = (CGFloat)move;
        [self applyInputStateWithHaptics:NO];
    }

    BOOL dockOpen = p2_savestates_is_open();
    if (dockOpen != _saveDockWasOpen) {
        _saveDockWasOpen = dockOpen;
        if (dockOpen) [self releaseAll];
    }

    // 100 Hz view-aligned CoreMotion gyro aiming
    BOOL playing = !_menuVisible && !self.effectiveControlsHidden && !dockOpen;
    if (rt_ios_gyro_available()) {
        rt_ios_gyro_set_orient([self orientationSign]);
        rt_ios_gyro_run(sensors_wanted(&_gyroIdleSince, playing, now));
        double d[2];
        rt_ios_gyro_take(d);
        if (playing) [self lookByX:(float)d[0] y:(float)d[1]];
    }

    // Held transient F6/F9 key release
    if (_heldKey.active && held_due(&_heldKey, 0.05)) {
        [self sendKey:(SDL_Scancode)_heldKey.code down:NO];
        _heldKey.active = 0;
    }

    // Physical controller shortcut: L2+R2+Options (or L1+R1+Options) toggles the Save States dock.
    BOOL combo = NO;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *gp = c.extendedGamepad;
        if (!gp) continue;
        BOOL opt = (gp.buttonOptions && gp.buttonOptions.pressed);
        BOOL triggers = (gp.leftTrigger.pressed && gp.rightTrigger.pressed) ||
                        (gp.leftShoulder.pressed && gp.rightShoulder.pressed);
        if (opt && triggers) { combo = YES; break; }
    }
    if (combo && !_padSaveComboHeld && !_settingsOpen) {
        p2_haptics_click(0.45f);
        if (_isL4D2) [self openSquadSheet];
        else p2_savestates_toggle(YES);
    }
    _padSaveComboHeld = combo;

    // Refresh live Local Multiplayer Squad status badge (~2 Hz)
    if (_isL4D2 && (now - _lastSquadPollAt) >= 0.5) {
        _lastSquadPollAt = now;
        BOOL hosting = l4d2_lan_is_hosting();
        int nearby = l4d2_lan_nearby_count();
        if (hosting != _squadHosting || nearby != _squadNearbyCount) {
            _squadHosting = hosting;
            _squadNearbyCount = nearby;
            [self setNeedsLayout];
        }
    }

    // Trackball inertia coasting when Swipe-to-Look thumb lifts after a flick
    if (_trackpadMode && !_menuVisible && _trackballActive && ![self hasActiveRole:P2TouchLookSwipe]) {
        float speed = hypotf(_trackballVel[0], _trackballVel[1]);
        if (speed > 18.0f) {
            [self lookByX:_trackballVel[0] * (float)stepDt y:_trackballVel[1] * (float)stepDt];
            float decay = expf(-7.2f * (float)stepDt);
            _trackballVel[0] *= decay;
            _trackballVel[1] *= decay;
        } else {
            _trackballVel[0] = _trackballVel[1] = 0.0f;
            _trackballActive = NO;
        }
    }

    // Virtual stick look mode (when Swipe Look is disabled in Settings)
    if (!_trackpadMode && !_menuVisible) {
        for (int i = 0; i < _slotCount; i++) {
            if (_slots[i].role == P2TouchLookSwipe) {
                float rx = 0, ry = 0;
                CGPoint vis = CGPointZero;
                eval_stick(_slots[i].origin, _geom.lookRingR, _slots[i].point, 0.08, 0.85, &rx, &ry, &vis);
                float mag = hypotf(rx, ry);
                if (mag > 0.001f) {
                    float scale = kStickLookSpeed * _lookSpeed * mag;
                    [self lookByX:rx * scale y:ry * scale];
                }
                break;
            }
        }
    }
#if TARGET_OS_SIMULATOR
    [self stepVerifyScript:now];
#endif
}

#if TARGET_OS_SIMULATOR
extern void rt_ios_engine_exec(const char *cmd);

- (void)stepVerifyScript:(CFTimeInterval)now {
    if (_menuVisible) return;
    if (!_verifyLoaded) {
        _verifyLoaded = YES;
        const char *home = getenv("HOME");
        if (!home || !*home) return;
        NSString *path = [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents/verify_controls.txt"];
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!text.length) return;
        NSMutableArray<NSString *> *lines = [NSMutableArray new];
        for (NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *t = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (t.length && ![t hasPrefix:@"#"]) [lines addObject:t];
        }
        if (!lines.count) return;
        _verifyLines = lines;
        _verifyIndex = 0;
        _verifyRunning = YES;
        _verifyActiveSlot = -1;
        _verifyStepEnd = now + 2.0; // Give rooftop intro 2s to settle
        fprintf(stderr, "[verify] Loaded %lu control test steps (bounds=%.0fx%.0f move=(%.1f,%.1f) face=(%.1f,%.1f) gap=%.1f)\n",
                (unsigned long)lines.count, self.bounds.size.width, self.bounds.size.height,
                _geom.moveCenter.x, _geom.moveCenter.y, _geom.faceCenter.x, _geom.faceCenter.y, _geom.faceGap);
        return;
    }
    if (!_verifyRunning) return;

    if (_verifyPanActive && _verifyStepEnd > _verifyStepStart) {
        double frac = fmin(1.0, fmax(0.0, (now - _verifyStepStart) / (_verifyStepEnd - _verifyStepStart)));
        CGPoint cur = CGPointMake(_verifyPanStart.x + _verifyPanDelta.x * frac,
                                  _verifyPanStart.y + _verifyPanDelta.y * frac);
        CGFloat dx = cur.x - _verifyPanLast.x;
        CGFloat dy = cur.y - _verifyPanLast.y;
        if (fabs(dx) > 0.01 || fabs(dy) > 0.01) {
            float g = kTrackpadLookSpeed * _lookSpeed;
            [self lookByX:(float)dx * g y:(float)dy * g];
            _verifyPanLast = cur;
        }
    }

    if (now < _verifyStepEnd) return;

    if (_verifyActiveSlot >= 0) {
        if (_verifyActiveSlot < _slotCount) {
            _slots[_verifyActiveSlot] = _slots[--_slotCount];
        }
        _verifyActiveSlot = -1;
        _verifyPanActive = 0;
        [self applyInputStateWithHaptics:NO];
    }

    if (_verifyIndex >= _verifyLines.count) {
        _verifyRunning = NO;
        fprintf(stderr, "[verify] ALL_STEPS_DONE\n");
        return;
    }

    NSString *line = _verifyLines[_verifyIndex++];
    const char *s = line.UTF8String;
    double x = 0, y = 0, dx = 0, dy = 0, ms = 0;
    if (sscanf(s, "wait %lf", &ms) == 1) {
        _verifyStepStart = now;
        _verifyStepEnd = now + ms / 1000.0;
        fprintf(stderr, "[verify] wait %.0f ms\n", ms);
    } else if (strncmp(s, "exec ", 5) == 0) {
        fprintf(stderr, "[verify] exec: %s\n", s + 5);
        rt_ios_engine_exec(s + 5);
        _verifyStepStart = now;
        _verifyStepEnd = now + 0.15;
    } else if (sscanf(s, "tap %lf %lf %lf", &x, &y, &ms) == 3) {
        if (_slotCount < P2_MAX_TOUCHES) {
            int idx = _slotCount++;
            P2TouchSlot *sl = &_slots[idx];
            memset(sl, 0, sizeof(*sl));
            sl->point = CGPointMake(x, y);
            sl->prevPoint = sl->point;
            [self assignRoleForSlot:sl];
            _verifyActiveSlot = idx;
            fprintf(stderr, "[verify] tap (%.1f, %.1f) hold %.0fms -> role=%ld btn=%d frames=%lu\n",
                    x, y, ms, (long)sl->role, sl->buttonIndex, (unsigned long)rt_ios_frames);
            [self applyInputStateWithHaptics:NO];
        }
        _verifyStepStart = now;
        _verifyStepEnd = now + ms / 1000.0;
    } else if (sscanf(s, "stick %lf %lf %lf %lf %lf", &x, &y, &dx, &dy, &ms) == 5) {
        if (_slotCount < P2_MAX_TOUCHES) {
            int idx = _slotCount++;
            P2TouchSlot *sl = &_slots[idx];
            memset(sl, 0, sizeof(*sl));
            sl->point = CGPointMake(x, y);
            sl->prevPoint = sl->point;
            [self assignRoleForSlot:sl];
            sl->point = CGPointMake(x + dx, y + dy);
            _verifyActiveSlot = idx;
            fprintf(stderr, "[verify] stick (%.1f, %.1f)+(%.1f, %.1f) hold %.0fms -> role=%ld vpad=%s frames=%lu\n",
                    x, y, dx, dy, ms, (long)sl->role, _vpad ? "YES" : "NO", (unsigned long)rt_ios_frames);
            [self applyInputStateWithHaptics:NO];
        }
        _verifyStepStart = now;
        _verifyStepEnd = now + ms / 1000.0;
    } else if (sscanf(s, "pan %lf %lf %lf %lf %lf", &x, &y, &dx, &dy, &ms) == 5) {
        if (_slotCount < P2_MAX_TOUCHES) {
            int idx = _slotCount++;
            P2TouchSlot *sl = &_slots[idx];
            memset(sl, 0, sizeof(*sl));
            sl->point = CGPointMake(x, y);
            sl->prevPoint = sl->point;
            [self assignRoleForSlot:sl];
            _verifyActiveSlot = idx;
            _verifyPanActive = (sl->role == P2TouchLookSwipe) ? 1 : 0;
            _verifyPanStart = CGPointMake(x, y);
            _verifyPanLast = _verifyPanStart;
            _verifyPanDelta = CGPointMake(dx, dy);
            fprintf(stderr, "[verify] pan (%.1f, %.1f)+(%.1f, %.1f) dur %.0fms -> role=%ld trackpadOK=%d frames=%lu\n",
                    x, y, dx, dy, ms, (long)sl->role, _verifyPanActive, (unsigned long)rt_ios_frames);
            [self applyInputStateWithHaptics:NO];
        }
        _verifyStepStart = now;
        _verifyStepEnd = now + ms / 1000.0;
    }
}
#endif

- (void)releaseAll {
    _slotCount = 0;
    _testMove = 0;
    _trackballVel[0] = _trackballVel[1] = 0.0f;
    _trackballActive = NO;
    _lastLookMoveAt = 0;
    if (_crouchLatched || _crouchHeldByButton) {
        _crouchLatched = NO;
        _crouchHeldByButton = NO;
        [self sendKey:SDL_SCANCODE_LCTRL down:NO];
    }
    if (_heldKey.active) {
        [self sendKey:(SDL_Scancode)_heldKey.code down:NO];
        _heldKey.active = 0;
    }
    _lookCarry[0] = _lookCarry[1] = 0.0f;
    [self applyInputStateWithHaptics:NO];
}

// ---- Multi-touch responder ----

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (_hardwareConnected && !_userRevealedOverHardware && _visMode == 0 && ![self useDeckStyle]) {
        _userRevealedOverHardware = YES;
        [self setNeedsLayout];
        return; // First tap reveals controls cleanly without firing a button.
    }
    for (UITouch *t in touches) {
        if (_slotCount >= P2_MAX_TOUCHES) break;
        CGPoint p = [t locationInView:self];
        P2TouchSlot *s = &_slots[_slotCount++];
        memset(s, 0, sizeof(*s));
        s->touch = t;
        s->point = p;
        s->prevPoint = p;
        s->prevStamp = t.timestamp;
        [self assignRoleForSlot:s];
        if (s->role == P2TouchLookSwipe) {
            // Touching down brakes the virtual trackball cleanly on target.
            _trackballVel[0] = _trackballVel[1] = 0.0f;
            _trackballActive = NO;
            _lastLookMoveAt = 0;
        }
    }
    [self applyInputStateWithHaptics:YES];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *t in touches) {
        for (int i = 0; i < _slotCount; i++) {
            if (_slots[i].touch == t) {
                P2TouchSlot *s = &_slots[i];
                CGPoint p = [t locationInView:self];
                CGFloat dx = p.x - s->prevPoint.x;
                CGFloat dy = p.y - s->prevPoint.y;
                NSTimeInterval dt = t.timestamp - s->prevStamp;
                s->point = p;
                BOOL fireDragAim = _isL4D2 && s->role == P2TouchButton &&
                    (s->buttonIndex == P2_BTN_ORANGE || s->buttonIndex == P2_BTN_BLUE);
                if ((s->role == P2TouchLookSwipe || fireDragAim) && _trackpadMode && !_menuVisible) {
                    double inst = dt > 1e-4 ? hypot(dx, dy) / dt : 0.0;
                    s->smoothSpeed = s->smoothSpeed > 0.0 ? (s->smoothSpeed * 0.65 + inst * 0.35) : inst;
                    float g = kTrackpadLookSpeed * _lookSpeed * trackpad_gain(s->smoothSpeed);
                    float mx = (float)dx * g;
                    float my = (float)dy * g;
                    [self lookByX:mx y:my];

                    double velDt = fmin(0.05, fmax(0.004, dt));
                    float vx = mx / (float)velDt;
                    float vy = my / (float)velDt;
                    float mag = hypotf(vx, vy);
                    const float maxVel = 3800.0f;
                    if (mag > maxVel) {
                        vx *= maxVel / mag;
                        vy *= maxVel / mag;
                    }
                    if (_lastLookMoveAt == 0.0 || (t.timestamp - _lastLookMoveAt) > 0.06) {
                        _trackballVel[0] = vx;
                        _trackballVel[1] = vy;
                    } else {
                        _trackballVel[0] = _trackballVel[0] * 0.45f + vx * 0.55f;
                        _trackballVel[1] = _trackballVel[1] * 0.45f + vy * 0.55f;
                    }
                    _lastLookMoveAt = t.timestamp;
                }
                s->prevPoint = p;
                s->prevStamp = t.timestamp;
                break;
            }
        }
    }
    [self applyInputStateWithHaptics:NO];
}

- (void)finishTouches:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled {
    for (UITouch *t in touches) {
        for (int i = 0; i < _slotCount; i++) {
            if (_slots[i].touch == t) {
                if (_slots[i].role == P2TouchLookSwipe) {
                    BOOL recentMove = !cancelled && _trackpadMode && !_menuVisible &&
                                      _lastLookMoveAt > 0.0 && (t.timestamp - _lastLookMoveAt) <= 0.045;
                    if (recentMove && hypotf(_trackballVel[0], _trackballVel[1]) >= 90.0f) {
                        _trackballActive = YES;
                    } else {
                        _trackballVel[0] = _trackballVel[1] = 0.0f;
                        _trackballActive = NO;
                    }
                }
                _slots[i] = _slots[--_slotCount];
                break;
            }
        }
    }
    [self applyInputStateWithHaptics:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self finishTouches:touches cancelled:NO];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self finishTouches:touches cancelled:YES];
}

- (void)resetLookCarry {
    _lookCarry[0] = _lookCarry[1] = 0.0f;
    _trackballVel[0] = _trackballVel[1] = 0.0f;
    _trackballActive = NO;
    _lastLookMoveAt = 0;
}

@end

// ---- C / Obj-C bridges for sdl_ios.m, scene_ios.m, and p2_settings_sheet.m ----

void rt_ios_touch_controls_attach(SDL_Window *window) {
    if (g_gamepad) return;
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!SDL_GetWindowWMInfo(window, &info)) return;
    UIView *sdlHost = info.info.uikit.window.rootViewController.view;
    UIView *target = p2_scene_overlay_view() ?: sdlHost;
    if (!target) return;
    g_gamepad = [[P2ApertureGamepadView alloc] initWithWindow:window host:sdlHost];
    [g_gamepad rehost];
    fprintf(stderr, "[ios] Flat Portal 2 gamepad & Duo UI attached\n");
}

void rt_ios_touch_controls_rehost(void) {
    [g_gamepad rehost];
}

void p2_controls_trigger_quicksave(void) {
    if (!g_gamepad) return;
    [g_gamepad tapKey:SDL_SCANCODE_F6];
    p2_haptics_quick_action();
}

void p2_controls_trigger_quickload(void) {
    if (!g_gamepad) return;
    [g_gamepad tapKey:SDL_SCANCODE_F9];
    p2_haptics_quick_action();
}

void p2_controls_trigger_pause(void) {
    if (!g_gamepad) return;
    [g_gamepad tapKey:SDL_SCANCODE_ESCAPE];
    p2_haptics_click(0.45f);
}

BOOL p2_controls_fps_visible(void) {
    return g_gamepad ? g_gamepad.fpsOverlay.isCounterVisible : NO;
}

void p2_controls_set_fps_visible(BOOL visible) {
    [g_gamepad.fpsOverlay setCounterVisible:visible persist:YES];
}

BOOL p2_controls_game_instructor(void) {
    return rt_ios_game_instructor() != 0;
}

void p2_controls_set_game_instructor(BOOL enabled) {
    rt_ios_set_game_instructor(enabled ? 1 : 0);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kInstructorKey];
}

BOOL p2_controls_trackpad_mode(void) {
    return g_gamepad ? g_gamepad.trackpadMode : YES;
}

void p2_controls_set_trackpad_mode(BOOL trackpad) {
    if (!g_gamepad) return;
    g_gamepad.trackpadMode = trackpad;
    [g_gamepad resetLookCarry];
    [NSUserDefaults.standardUserDefaults setBool:trackpad forKey:kTrackpadKey];
}

float p2_controls_look_speed(void) {
    return g_gamepad ? g_gamepad.lookSpeed : 1.0f;
}

void p2_controls_set_look_speed(float speed) {
    if (!g_gamepad) return;
    g_gamepad.lookSpeed = fminf(3.0f, fmaxf(0.4f, speed));
    [NSUserDefaults.standardUserDefaults setFloat:g_gamepad.lookSpeed forKey:kLookSpeedKey];
}

NSInteger p2_controls_visibility_mode(void) {
    return g_gamepad ? g_gamepad.visMode : 0;
}

void p2_controls_set_visibility_mode(NSInteger mode) {
    if (!g_gamepad) return;
    g_gamepad.visMode = MAX(0, MIN(2, mode));
    [NSUserDefaults.standardUserDefaults setInteger:g_gamepad.visMode forKey:kVisModeKey];
    [g_gamepad setNeedsLayout];
}

void p2_controls_set_settings_open(BOOL open) {
    if (!g_gamepad) return;
    g_gamepad.settingsOpen = open;
    [g_gamepad setNeedsLayout];
}

NSString *p2_controls_status_summary(void) {
    P2Layout l = p2_scene_current_layout();
    BOOL metal = atomic_load(&rt_ios_metal_active) != 0;
    NSInteger hinge = p2_scene_hinge_status();
    const char *hingeStr = hinge == 1 ? "Closed" : hinge == 2 ? "Partially Open (Tabletop)" : hinge == 3 ? "Fully Open" : "Standard";
    const char *modeStr = l.onTV ? "External TV (Pad-Only)" : l.separated ? "iPhone Duo DS Split" : l.customPicture ? "Landscape (Custom Viewport)" : "Landscape Fullscreen";
    return [NSString stringWithFormat:@"Renderer: %s\nLayout: %s\nHinge: %s\nGame Viewport: %.0f×%.0f pt",
            metal ? "Metal (libd3d9metal)" : "OpenGL ES (gl4es)",
            modeStr, hingeStr,
            l.game.size.width, l.game.size.height];
}
#endif
