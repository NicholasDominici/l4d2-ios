// Portal 2 iOS Save States backend: 8 persistent slots backed by native Source Engine
// .sav files (via VEngineClient015::ClientCmd_Unrestricted) + 16:9 JPEG screenshots
// captured cleanly from Metal (device) or OpenGL ES (simulator).
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <stdint.h>

#ifdef __OBJC__
#import <UIKit/UIKit.h>
#endif

#ifdef __OBJC__
NS_ASSUME_NONNULL_BEGIN
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define P2_SS_MAX_SLOTS 8

typedef struct {
    int slot;                // 1..P2_SS_MAX_SLOTS
    int occupied;            // 1 if .sav exists on disk
    uint64_t timestamp_unix; // Unix epoch seconds
    char level_name[128];    // Short map name (e.g. "sp_a2_laser_intro")
    char thumb_path[512];    // Absolute path to 16:9 JPEG thumbnail, or ""
} P2SaveSlotInfo;

#ifdef __OBJC__
typedef void (*P2SaveStateCallback)(int slot, int is_load, int ok, const char *_Nullable msg, void *_Nullable user);
#else
typedef void (*P2SaveStateCallback)(int slot, int is_load, int ok, const char *msg, void *user);
#endif

// List all 8 slots (slots 1..8 in ascending order). Returns count written.
int p2_ss_list_slots(P2SaveSlotInfo *out, int max_out);

// Request an async save into slot 1..8. Returns 1 if queued, 0 if busy/invalid.
// Completion callback is always invoked on the main thread.
#ifdef __OBJC__
int p2_ss_request_save(int slot, P2SaveStateCallback _Nullable cb, void *_Nullable user);
int p2_ss_request_load(int slot, P2SaveStateCallback _Nullable cb, void *_Nullable user);
#else
int p2_ss_request_save(int slot, P2SaveStateCallback cb, void *user);
int p2_ss_request_load(int slot, P2SaveStateCallback cb, void *user);
#endif

// Delete slot 1..8 (.sav, sidecars, thumbnail, and metadata). Returns 1 on success.
int p2_ss_delete_slot(int slot);

// Non-zero when Source Engine is currently in an active gameplay map (IsInGame).
int p2_ss_in_game(void);

// ---- Render-thread frame capture bridge (gl_ios.m & metal_ios.m) ----
// Single relaxed atomic check: zero overhead on normal frames.
int  p2_ss_capture_wanted(void);
void p2_ss_capture_submit_rgba(const uint8_t *pixels, int width, int height, int stride,
                               int flip_y, int is_bgra);

// ---- Guest-thread engine command bridge (game_state.c) ----
// Called on the Source Engine guest thread from rt_ios_game_state_poll().
#ifdef __OBJC__
void p2_ss_set_engine_state(int in_game, const char *_Nullable level_short);
#else
void p2_ss_set_engine_state(int in_game, const char *level_short);
#endif
int  p2_ss_poll_pending_command(char *cmd_out, int cmd_cap);

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__
// Request a one-shot capture of the next presented live game frame (for load ripple transition).
// Invokes completion on the main thread (with nil if capture timed out).
void p2_ss_capture_live_frame(void (^completion)(UIImage *_Nullable image));
NS_ASSUME_NONNULL_END
#endif

#endif // TARGET_OS_IPHONE
