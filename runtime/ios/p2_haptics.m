// CoreHaptics portal fire feedback + tactile button clicks modeled on DmDeviceHaptics.m.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "p2_haptics.h"
#import <CoreHaptics/CoreHaptics.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdio.h>
#include "env_ios.h"

static NSString *const kP2HapticsPrefKey = @"P2Haptics";

static CHHapticEngine *g_engine;
static BOOL g_coreHapticsSupported;
static BOOL g_enabled = YES;
static BOOL g_inited;
static UIImpactFeedbackGenerator *g_fallbackLight;
static UIImpactFeedbackGenerator *g_fallbackMedium;

static void stop_engine(void) {
    CHHapticEngine *old = g_engine;
    g_engine = nil;
    if (old) {
        old.resetHandler = ^{};
        old.stoppedHandler = ^(CHHapticEngineStoppedReason reason) { (void)reason; };
        [old stopWithCompletionHandler:nil];
    }
}

static BOOL ensure_engine(void) {
    if (!g_enabled || !g_coreHapticsSupported) return NO;
    if (g_engine) return YES;
    NSError *error = nil;
    CHHapticEngine *created = [[CHHapticEngine alloc] initAndReturnError:&error];
    if (!created) {
        fprintf(stderr, "[ios] CoreHaptics init failed: %s\n", error.localizedDescription.UTF8String);
        return NO;
    }
    created.playsHapticsOnly = YES;
    created.autoShutdownEnabled = YES;
    __weak CHHapticEngine *weakEngine = created;
    created.resetHandler = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_engine == weakEngine) {
                NSError *err = nil;
                if (![g_engine startAndReturnError:&err]) stop_engine();
            }
        });
    };
    created.stoppedHandler = ^(CHHapticEngineStoppedReason reason) {
        (void)reason;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_engine == weakEngine) g_engine = nil;
        });
    };
    if (![created startAndReturnError:&error]) {
        fprintf(stderr, "[ios] CoreHaptics start failed: %s\n", error.localizedDescription.UTF8String);
        return NO;
    }
    g_engine = created;
    return YES;
}

static void play_events(NSArray<CHHapticEvent *> *events) {
    if (!ensure_engine()) return;
    NSError *error = nil;
    CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:events parameters:@[] error:&error];
    if (!pattern) return;
    id<CHHapticPatternPlayer> player = [g_engine createPlayerWithPattern:pattern error:&error];
    if (!player) return;
    if (![player startAtTime:CHHapticTimeImmediate error:&error]) {
        // Engine may have auto-shutdown cleanly; restart once and retry.
        stop_engine();
        if (ensure_engine()) {
            player = [g_engine createPlayerWithPattern:pattern error:&error];
            if (player) [player startAtTime:CHHapticTimeImmediate error:&error];
        }
    }
}

void p2_haptics_init(void) {
    if (g_inited) return;
    g_inited = YES;
    g_coreHapticsSupported = CHHapticEngine.capabilitiesForHardware.supportsHaptics;
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kP2HapticsPrefKey];
    if (getenv("P2_HAPTICS")) {
        g_enabled = rt_ios_env_flag("P2_HAPTICS", 1) != 0;
    } else if (saved) {
        g_enabled = saved.boolValue;
    } else {
        g_enabled = YES;
    }
    if (!g_fallbackLight) {
        g_fallbackLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        g_fallbackMedium = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    }
    if (g_enabled && g_coreHapticsSupported) ensure_engine();
    fprintf(stderr, "[ios] haptics: %s (CoreHaptics=%s)\n",
            g_enabled ? "on" : "off", g_coreHapticsSupported ? "yes" : "fallback");
}

BOOL p2_haptics_supported(void) {
    p2_haptics_init();
    return g_coreHapticsSupported;
}

BOOL p2_haptics_enabled(void) {
    p2_haptics_init();
    return g_enabled;
}

void p2_haptics_set_enabled(BOOL enabled) {
    p2_haptics_init();
    g_enabled = enabled;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kP2HapticsPrefKey];
    setenv("P2_HAPTICS", enabled ? "1" : "0", 1);
    if (!enabled) stop_engine();
    else if (g_coreHapticsSupported) ensure_engine();
}

void p2_haptics_prepare(void) {
    p2_haptics_init();
    if (!g_enabled) return;
    if (g_coreHapticsSupported) ensure_engine();
    else {
        [g_fallbackLight prepare];
        [g_fallbackMedium prepare];
    }
}

// Blue Portal: crisp high-sharpness energy discharge + subtle 35 ms resonant decay.
void p2_haptics_fire_blue(void) {
    p2_haptics_init();
    if (!g_enabled) return;
    if (!g_coreHapticsSupported) {
        [g_fallbackMedium impactOccurredWithIntensity:0.85];
        [g_fallbackMedium prepare];
        return;
    }
    CHHapticEvent *snap = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticTransient
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.88f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.82f],
               ]
             relativeTime:0.0];
    CHHapticEvent *tail = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticContinuous
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.30f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.68f],
               ]
             relativeTime:0.015
                 duration:0.040];
    play_events(@[snap, tail]);
}

// Orange Portal: warm resonant thump + slightly deeper 45 ms decay so eyes-closed differentiation feels awesome.
void p2_haptics_fire_orange(void) {
    p2_haptics_init();
    if (!g_enabled) return;
    if (!g_coreHapticsSupported) {
        [g_fallbackMedium impactOccurredWithIntensity:0.95];
        [g_fallbackMedium prepare];
        return;
    }
    CHHapticEvent *thump = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticTransient
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.94f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.46f],
               ]
             relativeTime:0.0];
    CHHapticEvent *tail = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticContinuous
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.36f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.32f],
               ]
             relativeTime:0.018
                 duration:0.048];
    play_events(@[thump, tail]);
}

void p2_haptics_click(float intensity) {
    p2_haptics_init();
    if (!g_enabled) return;
    float clamped = fminf(1.0f, fmaxf(0.15f, intensity));
    if (!g_coreHapticsSupported) {
        [g_fallbackLight impactOccurredWithIntensity:clamped];
        [g_fallbackLight prepare];
        return;
    }
    CHHapticEvent *tap = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticTransient
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:clamped],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.65f],
               ]
             relativeTime:0.0];
    play_events(@[tap]);
}

void p2_haptics_quick_action(void) {
    p2_haptics_init();
    if (!g_enabled) return;
    if (!g_coreHapticsSupported) {
        [g_fallbackMedium impactOccurredWithIntensity:0.75];
        return;
    }
    CHHapticEvent *e1 = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticTransient
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.55f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.70f],
               ]
             relativeTime:0.0];
    CHHapticEvent *e2 = [[CHHapticEvent alloc]
        initWithEventType:CHHapticEventTypeHapticTransient
               parameters:@[
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:0.80f],
                   [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.85f],
               ]
             relativeTime:0.065];
    play_events(@[e1, e2]);
}
#endif
