// 100 Hz CoreMotion view-aligned gyro aiming (gyro_aim.c + iOS 27 deviceMotionBody).
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <CoreMotion/CoreMotion.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include "env_ios.h"
#include "gyro_aim.h"
#include "gyro_ios.h"
#include "scene_ios.h"

static NSString *const kP2GyroKey = @"P2Gyro";
static NSString *const kP2GyroSpeedKey = @"P2GyroSpeed";

static CMMotionManager *gyro_motion;
static NSOperationQueue *gyro_queue;
static os_unfair_lock gyro_lock = OS_UNFAIR_LOCK_INIT;
static double gyro_pending[2];
static _Atomic int gyro_generation;
static _Atomic int gyro_orient;
static _Atomic int gyro_enabled_flag;
static _Atomic int gyro_body_frame;
static _Atomic double gyro_speed_mult = 1.0;
static rt_gyro_params gyro_params;
static int gyro_running;
static __weak UIView *gyro_body_view;

static void ensure_motion_manager(void) {
    if (gyro_motion) return;
    CMMotionManager *motion = [CMMotionManager new];
    if (!motion.deviceMotionAvailable) {
        fprintf(stderr, "[ios] gyro: CoreMotion deviceMotion unavailable (simulator?)\n");
        return;
    }
    gyro_queue = [NSOperationQueue new];
    gyro_queue.name = @"p2.gyro";
    gyro_queue.maxConcurrentOperationCount = 1;
    gyro_queue.qualityOfService = NSQualityOfServiceUserInteractive;
    motion.deviceMotionUpdateInterval = 1.0 / 100.0;
    gyro_motion = motion;
}

static void bind_body_view_if_ready(void) {
    if (!gyro_motion || !gyro_body_view) return;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 270000
    if (@available(iOS 27.0, *)) {
        if ([gyro_motion respondsToSelector:@selector(setDeviceMotionBody:)]) {
            int was_running = gyro_running;
            if (was_running) rt_ios_gyro_run(0);
            gyro_motion.deviceMotionBody = gyro_body_view;
            atomic_store(&gyro_body_frame, 1);
            fprintf(stderr, "[ios] gyro: bound 100 Hz view-aligned deviceMotionBody\n");
            if (was_running) rt_ios_gyro_run(1);
        }
    }
#endif
}

void rt_ios_gyro_start(int on_by_default) {
    ensure_motion_manager();
    rt_gyro_params_from_env(&gyro_params);
    double env_speed = rt_ios_env_double("P2_GYRO_SPEED", 1.0, 0.1);
    NSNumber *savedSpeed = [NSUserDefaults.standardUserDefaults objectForKey:kP2GyroSpeedKey];
    double speed = getenv("P2_GYRO_SPEED") ? env_speed : (savedSpeed ? savedSpeed.doubleValue : 1.0);
    if (!(speed >= 0.25 && speed <= 4.0)) speed = 1.0;
    atomic_store(&gyro_speed_mult, speed);

    NSNumber *savedOn = [NSUserDefaults.standardUserDefaults objectForKey:kP2GyroKey];
    int on = getenv("P2_GYRO") ? rt_gyro_enabled(on_by_default) : (savedOn ? (savedOn.boolValue ? 1 : 0) : on_by_default);
    atomic_store(&gyro_enabled_flag, on);

    if (gyro_motion) {
        bind_body_view_if_ready();
        fprintf(stderr, "[ios] gyro: ready (enabled=%d, speed=%.2fx, bodyFrame=%d)\n",
                on, speed, atomic_load(&gyro_body_frame));
    }
}

void p2_gyro_set_body_view(void *uiview) {
    UIView *view = (__bridge UIView *)uiview;
    if (!view || view == gyro_body_view) return;
    gyro_body_view = view;
    ensure_motion_manager();
    bind_body_view_if_ready();
}

int p2_gyro_hardware_available(void) {
    ensure_motion_manager();
    return gyro_motion != nil;
}

int rt_ios_gyro_available(void) {
    return gyro_motion != nil && atomic_load(&gyro_enabled_flag) != 0;
}

int p2_gyro_is_enabled(void) {
    return atomic_load(&gyro_enabled_flag) != 0;
}

void p2_gyro_set_enabled(int enabled) {
    int on = enabled ? 1 : 0;
    atomic_store(&gyro_enabled_flag, on);
    [NSUserDefaults.standardUserDefaults setBool:(on != 0) forKey:kP2GyroKey];
    setenv("P2_GYRO", on ? "1" : "0", 1);
    if (!on) rt_ios_gyro_run(0);
    else ensure_motion_manager();
}

float p2_gyro_speed_get(void) {
    return (float)atomic_load(&gyro_speed_mult);
}

void p2_gyro_speed_set(float mult) {
    double clamped = fmin(3.0, fmax(0.25, (double)mult));
    atomic_store(&gyro_speed_mult, clamped);
    [NSUserDefaults.standardUserDefaults setDouble:clamped forKey:kP2GyroSpeedKey];
    char buf[32];
    snprintf(buf, sizeof(buf), "%.2f", clamped);
    setenv("P2_GYRO_SPEED", buf, 1);
}

void rt_ios_gyro_set_orient(int orient) {
    atomic_store(&gyro_orient, orient);
}

void rt_ios_gyro_run(int on) {
    int want = on && atomic_load(&gyro_enabled_flag) != 0;
    if (!gyro_motion || want == gyro_running) return;
    gyro_running = want;
    int generation = atomic_fetch_add(&gyro_generation, 1) + 1;
    if (want) {
        __block double last = 0;
        [gyro_motion startDeviceMotionUpdatesToQueue:gyro_queue withHandler:^(CMDeviceMotion *m, NSError *error) {
            (void)error;
            if (!m || atomic_load(&gyro_generation) != generation) return;
            double w[3] = {m.rotationRate.x, m.rotationRate.y, m.rotationRate.z};
            double g[3] = {m.gravity.x, m.gravity.y, m.gravity.z};
            double dt = last ? m.timestamp - last : 0.0;
            last = m.timestamp;

            rt_gyro_params local = gyro_params;
            local.counts_per_rad = RT_GYRO_COUNTS_PER_RAD * atomic_load(&gyro_speed_mult);
            int use_body = atomic_load(&gyro_body_frame);
            int eff_orient = use_body ? RT_BACKTAP_PORTRAIT : atomic_load(&gyro_orient);
            local.turn = use_body ? 0 : rt_ios_scene_wide_display();

            double d[2];
            if (!rt_gyro_delta(&local, w, g, eff_orient, dt, d)) return;
            os_unfair_lock_lock(&gyro_lock);
            if (atomic_load(&gyro_generation) == generation) {
                gyro_pending[0] += d[0];
                gyro_pending[1] += d[1];
            }
            os_unfair_lock_unlock(&gyro_lock);
        }];
    } else {
        [gyro_motion stopDeviceMotionUpdates];
        os_unfair_lock_lock(&gyro_lock);
        gyro_pending[0] = gyro_pending[1] = 0.0;
        os_unfair_lock_unlock(&gyro_lock);
    }
}

void rt_ios_gyro_take(double out[2]) {
    os_unfair_lock_lock(&gyro_lock);
    out[0] = gyro_pending[0];
    out[1] = gyro_pending[1];
    gyro_pending[0] = gyro_pending[1] = 0.0;
    os_unfair_lock_unlock(&gyro_lock);
}
#endif
