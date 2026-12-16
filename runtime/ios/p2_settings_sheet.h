// Native UIKit Page-Sheet Settings Drawer for Portal 2 iOS (runtime/ios/p2_settings_sheet.m).
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Live control callbacks implemented by runtime/ios/touch_controls.m.
void p2_controls_trigger_quicksave(void);
void p2_controls_trigger_quickload(void);
void p2_controls_trigger_pause(void);

BOOL p2_controls_fps_visible(void);
void p2_controls_set_fps_visible(BOOL visible);

BOOL p2_controls_game_instructor(void);
void p2_controls_set_game_instructor(BOOL enabled);

BOOL p2_controls_trackpad_mode(void);
void p2_controls_set_trackpad_mode(BOOL trackpad);

float p2_controls_look_speed(void);
void p2_controls_set_look_speed(float speed);

NSInteger p2_controls_visibility_mode(void); // 0 = Auto, 1 = Always, 2 = Hidden
void p2_controls_set_visibility_mode(NSInteger mode);

void p2_controls_set_settings_open(BOOL open);
NSString *p2_controls_status_summary(void);

// Present the native Aperture Science settings sheet from the overlay root controller.
void p2_settings_present(UIViewController *_Nullable presenter);

NS_ASSUME_NONNULL_END
#endif
