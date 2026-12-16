// Flat, non-skeuomorphic Portal 2 / Aperture signage skin renderer for iOS & iPhone Duo.
// Renders clean Retina CoreGraphics sprites for both:
//   - Flat translucent Landscape HUD overlay (translucent = YES)
//   - Flat matte OLED-charcoal iPhone Duo DS Split / TV deck (translucent = NO)
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

// Pure game-specific control set — every button maps 1:1 to a real in-game action.
// Portal 2: Jump/Crouch/Use/Zoom + Blue/Orange portals + Save/Pause.
// Left 4 Dead 2: Jump/Crouch/Use/Reload + Shove/Fire (with drag-to-aim) + Squad/Pause + Slots 1-5 & Flashlight.
typedef NS_ENUM(NSInteger, P2Btn) {
    P2_BTN_JUMP = 0,     // Space (+jump) — bottom of right thumb diamond
    P2_BTN_CROUCH,       // LCtrl (+duck) — right of right thumb diamond (tap latches / hold momentary)
    P2_BTN_USE,          // E (+use)      — left of right thumb diamond (interact / revive / safe room)
    P2_BTN_ZOOM,         // Portal 2: Middle Click (+zoom) / L4D2: R (+reload) — top of right thumb diamond
    P2_BTN_BLUE,         // Portal 2: Left Click (Blue) / L4D2: Right Click (Shove/Scope) — top-left shoulder
    P2_BTN_ORANGE,       // Portal 2: Right Click (Orange) / L4D2: Left Click (Fire/Melee) — top-right shoulder
    P2_BTN_SAVE,         // Portal 2: Save States dock / L4D2: Local Multiplayer Squad sheet — top-center left
    P2_BTN_PAUSE,        // Escape (Pause) — top-center right
    P2_BTN_SLOT1,        // L4D2: 1 (Primary weapon)
    P2_BTN_SLOT2,        // L4D2: 2 (Secondary / Melee)
    P2_BTN_SLOT3,        // L4D2: 3 (Throwable)
    P2_BTN_SLOT4,        // L4D2: 4 (Medkit / Defib)
    P2_BTN_SLOT5,        // L4D2: 5 (Pills / Adrenaline)
    P2_BTN_FLASHLIGHT,   // L4D2: F (Flashlight toggle)
    P2_BTN_COUNT
};

typedef struct {
    BOOL isDeck;             // YES = DS split / TV pad matte deck; NO = translucent landscape HUD overlay
    BOOL isL4D2;             // YES = Left 4 Dead 2 crimson/amber tactical skin & weapon strip
    CGFloat unit;            // layout scale
    CGRect bounds;           // full host view bounds
    CGRect deckRect;         // lower matte deck area (DS split / TV pad)
    CGRect controlsRect;     // active touch control bounds
    CGFloat foldLineY;       // Y of the crisp horizontal fold seam (in bounds coords)

    // Left dynamic analog walk stick
    CGPoint moveCenter;
    CGFloat moveRingR;
    CGFloat moveKnobR;

    // Right thumb action diamond (Jump / Use / Crouch / Zoom-or-Reload)
    CGPoint faceCenter;
    CGFloat faceGap;
    CGFloat faceR;

    // Floating swipe-to-look reticle / optional virtual look stick
    CGPoint lookCenter;
    CGFloat lookRingR;
    CGFloat lookKnobR;

    // Top shoulder triggers & center system pills
    CGRect blueRect;
    CGRect orangeRect;
    CGRect saveRect;
    CGRect pauseRect;
    CGRect gearRect;

    // L4D2 tactical weapon & utility bar (Slots 1-5 + Flashlight; CGRectZero on Portal 2)
    CGRect slotRects[6];

    BOOL hideControls;
    BOOL crouchLatched;
    BOOL flashlightOn;
    BOOL squadHosting;
    int squadNearbyCount;
} P2FlatSkinGeometry;

@interface P2ApertureDSSkin : NSObject
@property (nonatomic, readonly) CALayer *rootLayer;
- (instancetype)init NS_DESIGNATED_INITIALIZER;
- (void)attachToLayer:(CALayer *)parentLayer;
- (void)configureActive:(BOOL)active geometry:(P2FlatSkinGeometry)geom scale:(CGFloat)scale;
- (void)updateButtons:(uint32_t)buttonMask
     moveCenterOffset:(CGPoint)moveCenterOffset
           moveOffset:(CGPoint)moveOffset
             moveHeld:(BOOL)moveHeld
           lookCenter:(CGPoint)lookCenter
           lookOffset:(CGPoint)lookOffset
             lookHeld:(BOOL)lookHeld
       controlsHidden:(BOOL)controlsHidden
        crouchLatched:(BOOL)crouchLatched
     saveHoldProgress:(CGFloat)saveHoldProgress
         flashlightOn:(BOOL)flashlightOn;
@end

NS_ASSUME_NONNULL_END
#endif
