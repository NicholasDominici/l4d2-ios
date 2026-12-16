// Unified iPhone & iPhone Duo layout, orientation, custom viewport, and TV-mode math
// modeled on nxnative (DmLayout.h / DmRotation.h) and halo-ce-up (HaloDuoLayout.h).
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <math.h>
#include <string.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    CGRect game;          // Upper display rectangle (DS mode), full/custom rect (landscape), or CGRectZero (TV)
    CGRect controls;      // Interactive controls rectangle (below fold in DS mode, full bounds otherwise)
    BOOL separated;       // YES in DS mode (portrait or half-folded Duo tabletop)
    BOOL topSafeOnly;     // YES on Duo portrait so bottom home inset does not compress upper game screen
    BOOL customPicture;   // YES when DM_VIEWPORT_CUSTOM scales/positions the landscape viewport
    BOOL onTV;            // YES when game window is presented on an external display (pad-only mode)
    CGFloat foldTop;      // Top Y of the hinge / division band for seamless Aperture deck backdrop
} P2Layout;

static inline UIInterfaceOrientationMask p2_rotation_mask(const char *_Nullable value, UIInterfaceOrientationMask automatic) {
    if (value && !strcmp(value, "landscape")) return UIInterfaceOrientationMaskLandscape;
    if (value && !strcmp(value, "portrait")) return UIInterfaceOrientationMaskPortrait;
    return automatic;
}

static inline UIEdgeInsets p2_game_safe_insets(CGRect bounds, UIEdgeInsets insets, BOOL duoPortrait) {
    return duoPortrait && bounds.size.height > bounds.size.width
        ? UIEdgeInsetsMake(insets.top, 0, 0, 0)
        : insets;
}

static inline CGRect p2_aspect_fit(CGRect b, CGFloat aspect) {
    CGFloat w = b.size.width, h = b.size.height;
    if (w <= 0 || h <= 0 || aspect <= 0) return CGRectZero;
    if (w / h > aspect) w = h * aspect;
    else h = w / aspect;
    return CGRectMake(floor(CGRectGetMidX(b) - w * 0.5), floor(CGRectGetMidY(b) - h * 0.5), floor(w), floor(h));
}

static inline CGRect p2_horizontal_division(CGRect b, CGRect division) {
    if (CGRectIsNull(division) || division.size.width <= division.size.height) return CGRectNull;
    // Preserve zero-height inactive folds and clip regions during display handoff.
    CGFloat x = MAX(CGRectGetMinX(b), CGRectGetMinX(division));
    CGFloat y = MAX(CGRectGetMinY(b), CGRectGetMinY(division));
    CGFloat right = MIN(CGRectGetMaxX(b), CGRectGetMaxX(division));
    CGFloat bottom = MIN(CGRectGetMaxY(b), CGRectGetMaxY(division));
    if (right - x < b.size.width * 0.9 || bottom < y ||
        y <= CGRectGetMinY(b) || bottom >= CGRectGetMaxY(b)) return CGRectNull;
    return CGRectMake(x, y, right - x, bottom - y);
}

static inline P2Layout p2_layout(CGRect b, UIEdgeInsets insets, BOOL partiallyOpen, CGRect division, BOOL allowSplit) {
    P2Layout l = { b, b, NO, NO, NO, NO, 0 };
    if (CGRectIsEmpty(b) || !allowSplit) return l;
    division = p2_horizontal_division(b, division);
    BOOL portrait = b.size.height > b.size.width;
    if (!portrait && (!partiallyOpen || CGRectIsNull(division))) return l;
    if (CGRectIsNull(division)) {
        division = CGRectMake(b.origin.x, floor(CGRectGetMidY(b)), b.size.width, 0);
    }
    CGRect safe = UIEdgeInsetsInsetRect(b, insets);
    CGFloat topY = CGRectGetMinY(safe);
    CGFloat upperH = floor(CGRectGetMinY(division) - topY);
    CGRect upper = CGRectMake(CGRectGetMinX(b), topY, b.size.width, upperH);
    CGRect lower = CGRectMake(CGRectGetMinX(b), CGRectGetMaxY(division),
                              b.size.width, CGRectGetMaxY(b) - CGRectGetMaxY(division));
    if (upper.size.height < 80 || lower.size.height < 80) return l;
    l.game = upper;
    l.controls = lower;
    l.separated = YES;
    l.foldTop = CGRectGetMinY(division);
    return l;
}

static inline P2Layout p2_layout_pad_only(CGRect b) {
    return (P2Layout){ CGRectZero, b, NO, NO, NO, YES, 0 };
}

// Custom landscape viewport (DM_VIEWPORT_CUSTOM): scales the landscape picture to 60–100%
// and moves it within b by signed fractions (-1..1), keeping overlay controls anchored at screen edges.
static inline P2Layout p2_layout_custom_picture(P2Layout l, CGRect b, CGFloat scale, CGFloat x, CGFloat y) {
    if (l.separated || l.onTV || b.size.width <= b.size.height || CGRectIsEmpty(l.game)) return l;
    scale = isfinite(scale) ? fmin(fmax(scale, 0.6), 1.0) : 1.0;
    x = isfinite(x) ? fmin(fmax(x, -1.0), 1.0) : 0.0;
    y = isfinite(y) ? fmin(fmax(y, -1.0), 1.0) : 0.0;
    CGFloat w = floor(l.game.size.width * scale);
    CGFloat h = floor(l.game.size.height * scale);
    CGFloat left = CGRectGetMinX(b), top = CGRectGetMinY(b);
    CGFloat freeX = fmax(b.size.width - w, 0.0);
    CGFloat freeY = fmax(b.size.height - h, 0.0);
    l.game = CGRectMake(floor(left + freeX * (1.0 + x) * 0.5),
                        floor(top + freeY * (1.0 + y) * 0.5), w, h);
    l.customPicture = YES;
    return l;
}

// Live layout, rotation, viewport, and overlay controller hooks (implemented in scene_ios.m).
void p2_rotation_set(const char *_Nullable value);
const char *p2_rotation_get(void);

BOOL p2_viewport_custom_get(void);
CGFloat p2_viewport_scale_get(void);
CGFloat p2_viewport_x_get(void);
CGFloat p2_viewport_y_get(void);
void p2_viewport_set(BOOL custom, CGFloat scale, CGFloat x, CGFloat y);

P2Layout p2_scene_current_layout(void);
NSInteger p2_scene_hinge_status(void);
BOOL p2_scene_on_tv(void);
UIViewController *_Nullable p2_scene_overlay_vc(void);
UIView *_Nullable p2_scene_overlay_view(void);

NS_ASSUME_NONNULL_END
#endif
