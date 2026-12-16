// Floating frosted-glass Save States dock over the live Portal 2 viewport
// (identical UI & behavior to the Switch Duo Save States dock: 16:9 cards,
// iOS screenshot swoop on save, prismatic iridescent ripple on load,
// long-press context menu, inline action pill, and touch + gamepad navigation).
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Present or toggle the floating Save States dock anchored over the live game viewport.
void p2_savestates_present(BOOL openedByGamepad);
void p2_savestates_toggle(BOOL openedByGamepad);
void p2_savestates_dismiss(void);
BOOL p2_savestates_is_open(void);
void p2_savestates_relayout(void);

NS_ASSUME_NONNULL_END
#endif // TARGET_OS_IPHONE
