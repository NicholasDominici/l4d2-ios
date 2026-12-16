// CoreHaptics portal fire and tactile UI feedback engine (runtime/ios/p2_haptics.m).
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

void p2_haptics_init(void);
BOOL p2_haptics_supported(void);
BOOL p2_haptics_enabled(void);
void p2_haptics_set_enabled(BOOL enabled);

void p2_haptics_prepare(void);
void p2_haptics_fire_blue(void);
void p2_haptics_fire_orange(void);
void p2_haptics_click(float intensity);
void p2_haptics_quick_action(void);

NS_ASSUME_NONNULL_END
#endif
