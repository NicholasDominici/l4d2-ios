// Left 4 Dead 2 iOS Local Multiplayer (LAN + Peer-to-Peer Wi-Fi):
// - Zero-config Bonjour (_l4d2lan._udp, includesPeerToPeer=YES) + UDP broadcast beacon (27029)
// - Live Source Engine A2S_INFO ping & player count query
// - 1-tap Host Local Server (all 14 official campaigns, modes & difficulties) & 1-tap Join Nearby
// - Direct IP connect & QR room code fallback
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Engine command & telemetry bridge implemented in runtime/ios/game_state.c
void rt_ios_engine_exec(const char *cmd);
int  rt_ios_engine_in_game(void);
int  rt_ios_engine_is_connected(void);
int  rt_ios_engine_max_clients(void);
void rt_ios_engine_level(char *out, size_t cap);

// Start background nearby-game discovery (safe to call multiple times).
void l4d2_lan_start_background_discovery(void);

// Present the native Liquid Glass Local Multiplayer (Squad) sheet.
void l4d2_lan_present(UIViewController *presenter);

// Live status for HUD badge on the SQUAD pill.
int l4d2_lan_nearby_count(void);
int l4d2_lan_is_hosting(void);

// Quick solo launch helper (Dead Center Ch. 1) for Settings / menus.
void l4d2_lan_quick_solo_dead_center(void);

// Stop hosting (if active) and disconnect back to main menu.
void l4d2_lan_disconnect(void);

#ifdef __cplusplus
}
#endif
#endif
