// UIScene, DM_ROTATION, iPhone Duo fold/hinge detection (UIHingeInteraction + divisionRegionKind),
// custom landscape viewport scaling, and External TV pad-only mode (DmTVSceneDelegate).
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <SDL.h>
#include <SDL_syswm.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include "env_ios.h"
#include "game_ios.h"
#include "p2_elfprep.h"
#include "scene_ios.h"
#import "p2_layout.h"
#import "p2_savestates_view.h"

void rt_ios_touch_controls_rehost(void);   // touch_controls.m

static NSString *const kP2RotationKey       = @"DmRotation";
static NSString *const kP2ViewportCustomKey = @"DmViewportCustom";
static NSString *const kP2ViewportScaleKey  = @"DmViewportScale";
static NSString *const kP2ViewportXKey      = @"DmViewportX";
static NSString *const kP2ViewportYKey      = @"DmViewportY";

static UIWindowScene *connected;
static UIWindowScene *tv_scene;
static _Atomic int scene_w, scene_h;
static _Atomic int scene_orientation;
static _Atomic int scene_wide;
static _Atomic int waited;

static UIWindow *tracked_window;    // SDL's UIWindow (kept intact with SDL's rootViewController!)
static UIWindow *backdrop_window;   // Solid black backdrop behind scaled landscape / split views
static UIWindow *bootstrap_window;  // Pre-SDL launch placeholder window
static UIWindow *tv_backdrop_window;

static char g_rotation[16] = "auto";
static BOOL g_rotation_loaded;
static BOOL g_vp_loaded;
static BOOL g_vp_custom;
static CGFloat g_vp_scale = 1.0;
static CGFloat g_vp_x = 0.0;
static CGFloat g_vp_y = 0.0;

static P2Layout g_current_layout;
static BOOL g_partially_open;
static NSInteger g_hinge_status; // 0=Unknown, 1=Closed, 2=PartiallyOpen, 3=FullyOpen

@class P2OverlayWindow;
@class P2OverlayRootVC;
static P2OverlayWindow *overlay_window;
static P2OverlayRootVC *overlay_vc;

static void apply_layout(void);
static void tv_attach(void);
static void tv_detach(void);

static void load_prefs_once(void) {
    if (!g_rotation_loaded) {
        g_rotation_loaded = YES;
        const char *env = getenv("DM_ROTATION");
        NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:kP2RotationKey];
        const char *val = (env && *env) ? env : (saved.length ? saved.UTF8String : "auto");
        if (!strcmp(val, "landscape") || !strcmp(val, "portrait")) {
            snprintf(g_rotation, sizeof(g_rotation), "%s", val);
        } else {
            snprintf(g_rotation, sizeof(g_rotation), "auto");
        }
    }
    if (!g_vp_loaded) {
        g_vp_loaded = YES;
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        const char *ec = getenv("DM_VIEWPORT_CUSTOM");
        g_vp_custom = (ec && *ec) ? (atoi(ec) != 0) : [ud boolForKey:kP2ViewportCustomKey];
        const char *es = getenv("DM_VIEWPORT_SCALE");
        double sc = (es && *es) ? atof(es) : ([ud objectForKey:kP2ViewportScaleKey] ? [ud doubleForKey:kP2ViewportScaleKey] : 1.0);
        g_vp_scale = isfinite(sc) ? fmin(fmax(sc, 0.6), 1.0) : 1.0;
        const char *ex = getenv("DM_VIEWPORT_X");
        double vx = (ex && *ex) ? atof(ex) : [ud doubleForKey:kP2ViewportXKey];
        g_vp_x = isfinite(vx) ? fmin(fmax(vx, -1.0), 1.0) : 0.0;
        const char *ey = getenv("DM_VIEWPORT_Y");
        double vy = (ey && *ey) ? atof(ey) : [ud doubleForKey:kP2ViewportYKey];
        g_vp_y = isfinite(vy) ? fmin(fmax(vy, -1.0), 1.0) : 0.0;
    }
}

static BOOL wide_display(UIWindowScene *scene) {
    if (!scene) return NO;
    CGSize size = scene.coordinateSpace.bounds.size;
    return fmin(size.width, size.height) >= 500.0;
}

static BOOL split_allowed_for_scene(UIWindowScene *scene) {
    load_prefs_once();
    if (!rt_ios_env_flag("P2_PORTRAIT_SPLIT", 1)) return NO;
    if (!strcmp(g_rotation, "portrait")) return YES;
    if (!strcmp(g_rotation, "landscape")) return NO;
    // Auto: unfolded iPhone Duo (wide display / hinge open) or iPad supports portrait/tabletop DS split.
    if (g_hinge_status == 1) return NO;
    if (g_hinge_status == 2 || g_hinge_status == 3) return YES;
    return wide_display(scene) || UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
}

static BOOL g_setup_orientation_override = NO;

static UIInterfaceOrientationMask effective_orientation_mask(UIWindowScene *scene) {
    if (g_setup_orientation_override) {
        return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
            ? UIInterfaceOrientationMaskAll
            : UIInterfaceOrientationMaskAllButUpsideDown;
    }
    load_prefs_once();
    UIInterfaceOrientationMask autoMask;
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        autoMask = UIInterfaceOrientationMaskAll;
    } else if (split_allowed_for_scene(scene)) {
        autoMask = UIInterfaceOrientationMaskLandscape | UIInterfaceOrientationMaskPortrait;
    } else {
        autoMask = UIInterfaceOrientationMaskLandscape;
    }
    return p2_rotation_mask(g_rotation, autoMask);
}

static const char *sdl_hint_for_mask(UIInterfaceOrientationMask m) {
    BOOL l = (m & UIInterfaceOrientationMaskLandscape) != 0;
    BOOL p = (m & UIInterfaceOrientationMaskPortrait) != 0;
    if (l && p) return "LandscapeLeft LandscapeRight Portrait";
    if (p) return "Portrait";
    return "LandscapeLeft LandscapeRight";
}

static void sync_orientations(UIWindowScene *scene, BOOL forceRequest) {
    if (!scene) return;
    UIInterfaceOrientationMask mask = effective_orientation_mask(scene);
    const char *wanted = sdl_hint_for_mask(mask);
    const char *current = SDL_GetHint(SDL_HINT_ORIENTATIONS);
    if (!current || strcmp(current, wanted) != 0) {
        SDL_SetHint(SDL_HINT_ORIENTATIONS, wanted);
    }
    for (UIWindow *w in scene.windows) {
        for (UIViewController *vc = w.rootViewController; vc; vc = vc.presentedViewController) {
            [vc setNeedsUpdateOfSupportedInterfaceOrientations];
        }
    }
    static UIInterfaceOrientationMask lastRequested;
    UIInterfaceOrientation cur = scene.interfaceOrientation;
    BOOL disallowed = cur != UIInterfaceOrientationUnknown && !(mask & (1u << cur));
    if (forceRequest || lastRequested != mask || disallowed) {
        lastRequested = mask;
        UIWindowSceneGeometryPreferencesIOS *prefs =
            [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
        [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError *error) {
            fprintf(stderr, "[ios] orientation update (%s): %s\n", g_rotation, error.localizedDescription.UTF8String);
        }];
    }
}

// ---- Overlay root view with iPhone Duo divisionRegionKind + UIHingeInteraction ----

@interface P2DuoRootView : UIView
@end

@implementation P2DuoRootView
+ (BOOL)requiresConstraintBasedLayout { return YES; }
- (void)updateConstraints {
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        // Reading reservedRegionsOfKind here registers UIKit's automatic fold-band invalidation.
        [self reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind
                            options:UIViewReservedRegionQueryOptionsIncludeInactive];
        [self setNeedsLayout];
    }
#endif
    [super updateConstraints];
}
@end

@interface P2OverlayWindow : UIWindow
@end

@implementation P2OverlayWindow
// Pass through touches whenever no overlay control or presented sheet claims the point,
// so taps on Portal 2 menus reach SDL's UIWindow seamlessly!
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController) {
        return [super hitTest:point withEvent:event];
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit == self || hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}
@end

@interface P2OverlayRootVC : UIViewController
@property (nonatomic, strong) id tvAccessory;
@property (nonatomic, copy) NSString *layoutLog;
@end

@implementation P2OverlayRootVC

- (void)loadView {
    CGRect initial = connected ? connected.coordinateSpace.bounds : CGRectMake(0, 0, 100, 100);
    P2DuoRootView *v = [[P2DuoRootView alloc] initWithFrame:initial];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = UIColor.clearColor;
    v.opaque = NO;
    self.view = v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        __weak P2OverlayRootVC *weakSelf = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            (void)interaction;
            [weakSelf hingeChanged:update.hinge];
        }]];
    }
#endif
#if defined(__IPHONE_27_0)
    if (@available(iOS 27.0, *)) {
        UISceneConfiguration *c = [[UISceneConfiguration alloc] initWithName:@"TV"
                                                                 sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
        c.delegateClass = NSClassFromString(@"DmTVSceneDelegate");
        self.tvAccessory = [self registerSceneAccessory:[UISceneAccessory externalNonInteractiveSceneAccessoryWithConfiguration:c]];
    }
#endif
}

#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1)) {
    NSInteger status = hinge ? hinge.status : UIHingeStatusUnknown;
    BOOL changed = (g_hinge_status != status);
    g_hinge_status = status;
    g_partially_open = (status == UIHingeStatusPartiallyOpen);
    if (changed) {
        fprintf(stderr, "[ios] Duo hinge status %ld, angle %.2f\n", (long)status, hinge ? hinge.angle : 0.0);
        sync_orientations(connected, status == UIHingeStatusClosed);
    }
    [self.view setNeedsUpdateConstraints];
    [self.view setNeedsLayout];
    apply_layout();
}
#endif

- (CGRect)currentHorizontalDivisionInBounds:(CGRect)b {
    CGRect division = CGRectNull;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind
                                                                      options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
            CGRect candidate = p2_horizontal_division(b, region.frame);
            if (CGRectIsNull(division) && !CGRectIsNull(candidate)) division = candidate;
        }
    }
#endif
    return division;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    apply_layout();
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return effective_orientation_mask(connected);
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
@end

// Bootstrap controller before SDL creates its window.
@interface P2BootstrapController : UIViewController
@end
@implementation P2BootstrapController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return effective_orientation_mask(connected); }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

// External TV scene delegate (AirPlay / USB-C display -> game moves to TV, iPhone becomes pad-only!).
@interface P2TVRootVC : UIViewController
@end
@implementation P2TVRootVC
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = UIColor.blackColor; }
@end

@interface DmTVSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation DmTVSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)o {
    (void)session; (void)o;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    tv_scene = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:tv_scene];
    self.window.rootViewController = [P2TVRootVC new];
    self.window.backgroundColor = UIColor.blackColor;
    self.window.windowLevel = UIWindowLevelNormal - 1;
    self.window.hidden = NO;
    tv_backdrop_window = self.window;
    fprintf(stderr, "[ios] External TV connected: %.0fx%.0f points\n",
            tv_scene.coordinateSpace.bounds.size.width, tv_scene.coordinateSpace.bounds.size.height);
    tv_attach();
}
- (void)sceneDidDisconnect:(UIScene *)s {
    if (s == tv_scene) {
        tv_detach();
        tv_scene = nil;
        tv_backdrop_window = nil;
    }
    self.window = nil;
}
@end

static void ensure_overlay_window(void) {
    if (!connected) return;
    if (!backdrop_window) {
        backdrop_window = [[UIWindow alloc] initWithWindowScene:connected];
        backdrop_window.rootViewController = [P2BootstrapController new];
        backdrop_window.backgroundColor = UIColor.blackColor;
        backdrop_window.windowLevel = UIWindowLevelNormal - 1;
        backdrop_window.userInteractionEnabled = NO;
    }
    if (backdrop_window.windowScene != connected) backdrop_window.windowScene = connected;
    backdrop_window.hidden = NO;

    if (!overlay_window) {
        overlay_vc = [P2OverlayRootVC new];
        overlay_window = [[P2OverlayWindow alloc] initWithWindowScene:connected];
        overlay_window.rootViewController = overlay_vc;
        overlay_window.backgroundColor = UIColor.clearColor;
        overlay_window.opaque = NO;
        overlay_window.windowLevel = UIWindowLevelNormal + 1;
    }
    if (overlay_window.windowScene != connected) overlay_window.windowScene = connected;
    overlay_window.hidden = NO;
}

static void record_scene_metrics(UIWindowScene *scene, CGRect gameRect) {
    CGSize size = CGRectIsEmpty(gameRect) ? scene.coordinateSpace.bounds.size : gameRect.size;
    atomic_store(&scene_w, (int)lround(fmax(size.width, size.height)));
    atomic_store(&scene_h, (int)lround(fmin(size.width, size.height)));
    atomic_store(&scene_orientation, (int)scene.interfaceOrientation);
    atomic_store(&scene_wide, wide_display(scene) ? 1 : 0);
}

static void tv_attach(void) {
    if (!tv_scene || !tracked_window) return;
    CGRect tb = tv_scene.coordinateSpace.bounds;
    CGRect fitted = p2_aspect_fit(tb, 16.0 / 9.0);
    tracked_window.windowScene = tv_scene;
    tracked_window.frame = fitted;
    tracked_window.windowLevel = UIWindowLevelNormal;
    tracked_window.hidden = NO;
    [tracked_window layoutIfNeeded];
    apply_layout();
}

static void tv_detach(void) {
    if (!tracked_window || !connected) return;
    tracked_window.windowScene = connected;
    tracked_window.windowLevel = UIWindowLevelNormal;
    [tracked_window makeKeyAndVisible];
    apply_layout();
    fprintf(stderr, "[ios] External TV disconnected: game returned to device display\n");
}

static void apply_layout(void) {
    if (!connected) return;
    load_prefs_once();
    ensure_overlay_window();

    CGRect b = connected.coordinateSpace.bounds;
    if (CGRectIsEmpty(b)) return;
    // Never assign .frame on full-scene UIWindows managed by UIWindowScene; UIKit owns their
    // bounds & rotation transforms automatically.

    BOOL onTV = (tv_scene != nil && tracked_window != nil && tracked_window.windowScene == tv_scene);
    CGRect division = overlay_vc ? [overlay_vc currentHorizontalDivisionInBounds:b] : CGRectNull;
    BOOL allowSplit = split_allowed_for_scene(connected);
    BOOL duoPortrait = allowSplit && b.size.height > b.size.width &&
                       (g_hinge_status != 0 || !CGRectIsNull(division) || wide_display(connected));
    UIEdgeInsets rawInsets = overlay_vc.view.safeAreaInsets;
    UIEdgeInsets gameInsets = p2_game_safe_insets(b, rawInsets, duoPortrait);

    P2Layout layout = onTV
        ? p2_layout_pad_only(b)
        : p2_layout(b, gameInsets, g_partially_open, division, allowSplit);
    if (!onTV && g_vp_custom) {
        layout = p2_layout_custom_picture(layout, b, g_vp_scale, g_vp_x, g_vp_y);
    }
    layout.topSafeOnly = duoPortrait;
    g_current_layout = layout;

    record_scene_metrics(connected, onTV ? tv_scene.coordinateSpace.bounds : layout.game);
    sync_orientations(connected, NO);

    if (tracked_window && !onTV) {
        if (tracked_window.windowScene != connected) tracked_window.windowScene = connected;
        CGRect wanted = CGRectIsEmpty(layout.game) ? b : layout.game;
        BOOL fullScene = CGRectEqualToRect(wanted, b);
        if (!fullScene || !CGRectEqualToRect(tracked_window.bounds, b)) {
            if (!CGRectEqualToRect(tracked_window.frame, wanted)) {
                tracked_window.frame = wanted;
                [tracked_window layoutIfNeeded];
            }
        }
    } else if (tracked_window && onTV) {
        CGRect fitted = p2_aspect_fit(tv_scene.coordinateSpace.bounds, 16.0 / 9.0);
        if (!CGRectEqualToRect(tracked_window.frame, fitted)) {
            tracked_window.frame = fitted;
            [tracked_window layoutIfNeeded];
        }
    }

    NSString *line = [NSString stringWithFormat:@"%s, rot=%s, hinge=%ld%s, game=%@, controls=%@",
                      onTV ? "TV pad-only" : layout.separated ? "Duo DS split" : layout.customPicture ? "overlay custom" : "overlay",
                      g_rotation, (long)g_hinge_status, g_partially_open ? " (half-open)" : "",
                      NSStringFromCGRect(layout.game), NSStringFromCGRect(layout.controls)];
    if (![line isEqualToString:overlay_vc.layoutLog]) {
        overlay_vc.layoutLog = line;
        fprintf(stderr, "[ios] layout: %s\n", line.UTF8String);
    }
    rt_ios_touch_controls_rehost();
    p2_savestates_relayout();
}

// ---- Primary Scene Delegate ----

@interface P2SceneDelegate : UIResponder <UIWindowSceneDelegate>
@end

@implementation P2SceneDelegate

static BOOL setup_required_at_launch(void) {
    const char *home = getenv("HOME");
    if (!home || !*home) return NO;
    const rt_ios_game *game = rt_ios_current_game();
    const char *gameName = (game && game->name) ? game->name : "portal2";
    const char *gameMod = (game && game->mod) ? game->mod : "portal2";
    NSString *docs = [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *pak = [NSString stringWithFormat:@"game/%s/pak01_dir.vpk", gameMod];
    BOOL hasGame = [fm fileExistsAtPath:[docs stringByAppendingPathComponent:pak]];
    NSString *prep = [docs stringByAppendingPathComponent:@"prep"];
    BOOL hasPrep = p2_elfprep_is_ready(gameName, prep.fileSystemRepresentation) != 0;
    return !(hasGame && hasPrep);
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    connected = (UIWindowScene *)scene;
    load_prefs_once();
    if (!tracked_window && setup_required_at_launch()) {
        g_setup_orientation_override = YES;
    }
    CGRect bounds = connected.coordinateSpace.bounds;
    record_scene_metrics(connected, bounds);
    sync_orientations(connected, !g_setup_orientation_override);

    if (tracked_window) {
        if (!tv_scene) {
            tracked_window.windowScene = connected;
            [tracked_window makeKeyAndVisible];
        }
        apply_layout();
    } else {
        bootstrap_window.hidden = YES;
        bootstrap_window = [[UIWindow alloc] initWithWindowScene:connected];
        bootstrap_window.rootViewController = [P2BootstrapController new];
        bootstrap_window.backgroundColor = UIColor.blackColor;
        [bootstrap_window makeKeyAndVisible];
    }
    fprintf(stderr, "[ios] scene connected: %.0fx%.0f points, scale %.2f\n",
            bounds.size.width, bounds.size.height, connected.screen.scale);
}

- (void)windowScene:(UIWindowScene *)windowScene
    didUpdateCoordinateSpace:(id<UICoordinateSpace>)previousCoordinateSpace
        interfaceOrientation:(UIInterfaceOrientation)previousInterfaceOrientation
             traitCollection:(UITraitCollection *)previousTraitCollection {
    (void)previousCoordinateSpace; (void)previousInterfaceOrientation; (void)previousTraitCollection;
    if (windowScene != connected) return;
    apply_layout();
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    if (scene != connected) return;
    connected = nil;
    atomic_store(&scene_w, 0);
    atomic_store(&scene_h, 0);
    atomic_store(&scene_orientation, 0);
    atomic_store(&scene_wide, 0);
}

@end

// ---- SDL2 statusBarOrientation & UIScreen.mainScreen.bounds compatibility overrides ----

static CGRect (*original_screen_bounds)(id, SEL);

__attribute__((constructor)) static void install_screen_overrides(void) {
    if (!rt_ios_env_flag("P2_SCREEN_KEYBOARD", 0)) {
        SDL_SetHint(SDL_HINT_ENABLE_SCREEN_KEYBOARD, "0");
    }
    Method orientation = class_getInstanceMethod(UIApplication.class, @selector(statusBarOrientation));
    if (orientation) {
        method_setImplementation(orientation, imp_implementationWithBlock(^UIInterfaceOrientation(UIApplication *application) {
            (void)application;
            UIInterfaceOrientation value = (UIInterfaceOrientation)atomic_load(&scene_orientation);
            return UIInterfaceOrientationIsLandscape(value) ? value : UIInterfaceOrientationLandscapeRight;
        }));
    }
    Method bounds = class_getInstanceMethod(UIScreen.class, @selector(bounds));
    if (!bounds) return;
    original_screen_bounds = (CGRect (*)(id, SEL))method_getImplementation(bounds);
    method_setImplementation(bounds, imp_implementationWithBlock(^CGRect(UIScreen *screen) {
        int w = atomic_load(&scene_w), h = atomic_load(&scene_h);
        if (w && h && screen == UIScreen.mainScreen) return CGRectMake(0, 0, w, h);
        return original_screen_bounds(screen, @selector(bounds));
    }));
}

// ---- Public runtime & layout APIs ----

int rt_ios_is_iphone_duo(void) {
    static _Atomic int duo = -1;
    int known = atomic_load(&duo);
    if (known >= 0) return known;
    char model[64] = {0};
    const char *simulated = getenv("SIMULATOR_MODEL_IDENTIFIER");
    if (simulated) snprintf(model, sizeof(model), "%s", simulated);
    else {
        size_t size = sizeof(model) - 1;
        sysctlbyname("hw.machine", model, &size, NULL, 0);
    }
    known = !strcmp(model, "iPhone19,4");
    atomic_store(&duo, known);
    fprintf(stderr, "[ios] device model %s%s\n", model, known ? " (iPhone Duo)" : "");
    return known;
}

int rt_ios_scene_wait(double seconds) {
    if (![NSThread isMainThread]) return atomic_load(&scene_w) != 0;
    if (!connected && !atomic_exchange(&waited, 1)) {
        CFTimeInterval deadline = CACurrentMediaTime() + seconds;
        while (!connected && CACurrentMediaTime() < deadline)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        if (!connected) fprintf(stderr, "[ios] no scene connected after %.0f s\n", seconds);
    }
    static BOOL landscape_waited;
    if (connected && !landscape_waited && !split_allowed_for_scene(connected)) {
        landscape_waited = YES;
        CFTimeInterval start = CACurrentMediaTime();
        while (connected.coordinateSpace.bounds.size.height > connected.coordinateSpace.bounds.size.width &&
               CACurrentMediaTime() < start + 2.5) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        }
        record_scene_metrics(connected, connected.coordinateSpace.bounds);
    }
    return atomic_load(&scene_w) != 0;
}

void rt_ios_scene_ignore_screen_changes(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class watch = NSClassFromString(@"SDL_DisplayWatch");
        if (!watch) return;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:watch name:@"UIScreenDidConnectNotification" object:nil];
        [center removeObserver:watch name:@"UIScreenDidDisconnectNotification" object:nil];
    });
}

void rt_ios_scene_adopt(SDL_Window *sdl_window) {
    SDL_SysWMinfo info;
    SDL_VERSION(&info.version);
    if (!sdl_window || !SDL_GetWindowWMInfo(sdl_window, &info)) return;
    UIWindow *window = info.info.uikit.window;
    if (window && !window.windowScene && connected) window.windowScene = connected;
    tracked_window = window;
    tracked_window.windowLevel = UIWindowLevelNormal;
    if (tracked_window.rootViewController) {
        static dispatch_once_t sdlOrientOnce;
        Class sdlVC = [tracked_window.rootViewController class];
        dispatch_once(&sdlOrientOnce, ^{
            Method m = class_getInstanceMethod(sdlVC, @selector(supportedInterfaceOrientations));
            if (m) {
                method_setImplementation(m, imp_implementationWithBlock(^UIInterfaceOrientationMask(id self) {
                    (void)self;
                    return effective_orientation_mask(connected);
                }));
            }
        });
    }
    bootstrap_window.hidden = YES;
    bootstrap_window = nil;
    if (g_setup_orientation_override) {
        g_setup_orientation_override = NO;
        sync_orientations(connected, YES);
    }
    if (tv_scene) tv_attach();
    else apply_layout();
}

int rt_ios_scene_wide_display(void) { return atomic_load(&scene_wide); }
int rt_ios_scene_split(void) { return g_current_layout.separated ? 1 : 0; }
void *rt_ios_scene_controls_view(void) { return overlay_vc ? (__bridge void *)overlay_vc.view : NULL; }

void rt_ios_scene_resync(SDL_Window *sdl_window) {
    UIView *view = tracked_window.rootViewController.view;
    if (!sdl_window || !view || ![NSThread isMainThread]) return;
    apply_layout();
    int w = 0, h = 0;
    SDL_GetWindowSize(sdl_window, &w, &h);
    CGSize size = view.bounds.size;
    if ((int)size.width == w && (int)size.height == h) return;
    [view setNeedsLayout];
    [view layoutIfNeeded];
}

void p2_rotation_set(const char *value) {
    load_prefs_once();
    if (value && *value) {
        if (!strcmp(value, "landscape") || !strcmp(value, "portrait") || !strcmp(value, "auto")) {
            snprintf(g_rotation, sizeof(g_rotation), "%s", value);
            setenv("DM_ROTATION", g_rotation, 1);
            [NSUserDefaults.standardUserDefaults setObject:@(g_rotation) forKey:kP2RotationKey];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        sync_orientations(connected, YES);
        apply_layout();
    });
}

const char *p2_rotation_get(void) {
    load_prefs_once();
    return g_rotation;
}

BOOL p2_viewport_custom_get(void) { load_prefs_once(); return g_vp_custom; }
CGFloat p2_viewport_scale_get(void) { load_prefs_once(); return g_vp_scale; }
CGFloat p2_viewport_x_get(void) { load_prefs_once(); return g_vp_x; }
CGFloat p2_viewport_y_get(void) { load_prefs_once(); return g_vp_y; }

void p2_viewport_set(BOOL custom, CGFloat scale, CGFloat x, CGFloat y) {
    load_prefs_once();
    g_vp_custom = custom;
    g_vp_scale = isfinite(scale) ? fmin(fmax(scale, 0.6), 1.0) : 1.0;
    g_vp_x = isfinite(x) ? fmin(fmax(x, -1.0), 1.0) : 0.0;
    g_vp_y = isfinite(y) ? fmin(fmax(y, -1.0), 1.0) : 0.0;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setBool:g_vp_custom forKey:kP2ViewportCustomKey];
    [ud setDouble:g_vp_scale forKey:kP2ViewportScaleKey];
    [ud setDouble:g_vp_x forKey:kP2ViewportXKey];
    [ud setDouble:g_vp_y forKey:kP2ViewportYKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        apply_layout();
    });
}

P2Layout p2_scene_current_layout(void) { return g_current_layout; }
NSInteger p2_scene_hinge_status(void) { return g_hinge_status; }
BOOL p2_scene_on_tv(void) { return tv_scene != nil; }
UIViewController *p2_scene_overlay_vc(void) { return overlay_vc; }
UIView *p2_scene_overlay_view(void) { return overlay_vc.view; }

void p2_scene_set_setup_orientation_override(BOOL allow_all) {
    BOOL changed = (g_setup_orientation_override != allow_all);
    g_setup_orientation_override = allow_all;
    if (connected) {
        sync_orientations(connected, changed && !allow_all);
    }
}

UIWindow *p2_scene_bootstrap_window(void) {
    if (![NSThread isMainThread] || !connected) return nil;
    if (!bootstrap_window) {
        bootstrap_window = [[UIWindow alloc] initWithWindowScene:connected];
        bootstrap_window.rootViewController = [P2BootstrapController new];
        bootstrap_window.backgroundColor = UIColor.blackColor;
    }
    [bootstrap_window makeKeyAndVisible];
    return bootstrap_window;
}

void rt_ios_scene_show_missing_data_alert(const char *app_name, const char *missing_folders) {
    if (![NSThread isMainThread] || !connected) return;
    if (!bootstrap_window) {
        bootstrap_window = [[UIWindow alloc] initWithWindowScene:connected];
        bootstrap_window.rootViewController = [P2BootstrapController new];
        bootstrap_window.backgroundColor = UIColor.blackColor;
    }
    [bootstrap_window makeKeyAndVisible];
    UIViewController *host = bootstrap_window.rootViewController;
    if (!host) return;

    NSString *name = (app_name && *app_name) ? [NSString stringWithUTF8String:app_name] : @"Portal 2";
    NSString *missing = (missing_folders && *missing_folders) ? [NSString stringWithUTF8String:missing_folders] : @"game, prep, linux";
    NSString *title = [NSString stringWithFormat:@"%@ Game Data Required", name];
    NSString *msg = [NSString stringWithFormat:
        @"Copy the companion game/, prep/, and linux/ folders into:\n\n"
        @"Files → On My iPhone/iPad → %@\n"
        @"(or Finder → your device → Files over USB)\n\n"
        @"Missing folders: %@\n\n"
        @"Tap Check Again once copied.", name, missing];

    __block BOOL done = NO;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Check Again"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        (void)a;
        done = YES;
    }]];
    [host presentViewController:alert animated:YES completion:nil];
    while (!done) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
    }
}
#endif
