// CoreMotion 100 Hz view-aligned gyro aiming on iOS (runtime/ios/gyro_ios.m).
// Uses CMMotionManager.deviceMotionBody on iOS 27.0+ for exact screen-aligned motion
// across all orientations and both iPhone Duo displays.
#pragma once

void rt_ios_gyro_start(int on_by_default);
int rt_ios_gyro_available(void);
void rt_ios_gyro_run(int on);
void rt_ios_gyro_set_orient(int orient);
void rt_ios_gyro_take(double out[2]);

// Live settings & iOS 27 view-aligned body frame binding.
void p2_gyro_set_body_view(void *uiview);
int p2_gyro_hardware_available(void);
int p2_gyro_is_enabled(void);
void p2_gyro_set_enabled(int enabled);
float p2_gyro_speed_get(void);
void p2_gyro_speed_set(float mult);
