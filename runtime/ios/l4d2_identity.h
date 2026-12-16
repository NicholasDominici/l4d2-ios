// Persistent per-device player identity (SteamID64 + display name) for iOS local multiplayer.
// Uses the user's real SteamID64 & account name when signed in via Steam, falling back to a
// persistent unique per-device SteamID64 and editable nickname so nearby friends never collide.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Unique persistent SteamID64 for this device/user (real SteamID if logged in, else per-device ID).
uint64_t rt_ios_player_steam_id(void);

// Player display name (custom nickname > Steam account name > sanitized device name > "Survivor").
// Returns a static NUL-terminated UTF-8 buffer safe for Source Engine / ISteamFriends.
const char *rt_ios_player_name(void);

// Persist custom nickname (empty/NULL clears override and falls back to Steam/device name).
void rt_ios_set_player_name(const char *name);

// Called by in-app Steam login upon successful authentication to record real Steam identity.
void rt_ios_record_steam_identity(uint64_t steam_id, const char *account_name);

#ifdef __cplusplus
}
#endif
