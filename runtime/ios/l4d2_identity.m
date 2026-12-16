// Persistent per-device player identity for iOS & iPhone Duo local multiplayer.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "l4d2_identity.h"

static NSString *const kSteamIDKey       = @"L4D2SteamID64";
static NSString *const kLocalSteamIDKey  = @"L4D2LocalSteamID64";
static NSString *const kSteamAccountKey  = @"L4D2SteamAccountName";
static NSString *const kCustomNameKey    = @"L4D2PlayerName";

static pthread_mutex_t g_id_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_cached_steam_id = 0;
static char g_cached_name[64] = "";

static void sanitize_name(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    size_t o = 0;
    if (src) {
        for (const unsigned char *p = (const unsigned char *)src; *p && o + 1 < cap; ++p) {
            unsigned char ch = *p;
            if (ch == '"' || ch == ';' || ch == '\n' || ch == '\r' || ch == '\t') ch = ' ';
            if (ch >= 0x20 && ch != 0x7f) dst[o++] = (char)ch;
        }
    }
    while (o > 0 && dst[o - 1] == ' ') --o;
    size_t lead = 0;
    while (lead < o && dst[lead] == ' ') ++lead;
    if (lead > 0) {
        memmove(dst, dst + lead, o - lead);
        o -= lead;
    }
    dst[o] = '\0';
}

uint64_t rt_ios_player_steam_id(void) {
    pthread_mutex_lock(&g_id_lock);
    if (g_cached_steam_id) {
        uint64_t id = g_cached_steam_id;
        pthread_mutex_unlock(&g_id_lock);
        return id;
    }
    @autoreleasepool {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSNumber *realID = [ud objectForKey:kSteamIDKey];
        uint64_t id = realID ? realID.unsignedLongLongValue : 0;
        if (id < 76561197960265728ULL) {
            NSNumber *localID = [ud objectForKey:kLocalSteamIDKey];
            id = localID ? localID.unsignedLongLongValue : 0;
            if (id < 76561197960265728ULL) {
                uint32_t acct = 1000u + arc4random_uniform(0x3ffffff0u);
                id = 76561197960265728ULL + (uint64_t)acct;
                [ud setObject:@(id) forKey:kLocalSteamIDKey];
            }
        }
        g_cached_steam_id = id;
    }
    uint64_t result = g_cached_steam_id;
    pthread_mutex_unlock(&g_id_lock);
    return result;
}

static void refresh_name_locked(void) {
    @autoreleasepool {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *custom = [ud stringForKey:kCustomNameKey];
        if (custom.length) {
            sanitize_name(custom.UTF8String, g_cached_name, sizeof(g_cached_name));
            if (g_cached_name[0]) return;
        }
        NSString *steam = [ud stringForKey:kSteamAccountKey];
        if (steam.length) {
            sanitize_name(steam.UTF8String, g_cached_name, sizeof(g_cached_name));
            if (g_cached_name[0]) return;
        }
        NSString *dev = UIDevice.currentDevice.name;
        if (dev.length) {
            // Trim generic "'s iPhone" suffix for cleaner scoreboard names if present
            NSString *clean = dev;
            for (NSString *suffix in @[@"\u2019s iPhone Duo", @"'s iPhone Duo",
                                       @"\u2019s iPhone", @"'s iPhone",
                                       @"\u2019s iPad", @"'s iPad",
                                       @"\u2019 iPhone Duo", @"' iPhone Duo",
                                       @"\u2019 iPhone", @"' iPhone"]) {
                if ([clean hasSuffix:suffix] && clean.length > suffix.length + 1) {
                    clean = [clean substringToIndex:clean.length - suffix.length];
                    break;
                }
            }
            sanitize_name(clean.UTF8String, g_cached_name, sizeof(g_cached_name));
            if (g_cached_name[0]) return;
        }
        snprintf(g_cached_name, sizeof(g_cached_name), "Survivor");
    }
}

const char *rt_ios_player_name(void) {
    pthread_mutex_lock(&g_id_lock);
    if (!g_cached_name[0]) refresh_name_locked();
    pthread_mutex_unlock(&g_id_lock);
    return g_cached_name;
}

void rt_ios_set_player_name(const char *name) {
    pthread_mutex_lock(&g_id_lock);
    @autoreleasepool {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        char clean[64] = "";
        if (name && *name) sanitize_name(name, clean, sizeof(clean));
        if (clean[0]) {
            [ud setObject:[NSString stringWithUTF8String:clean] forKey:kCustomNameKey];
        } else {
            [ud removeObjectForKey:kCustomNameKey];
        }
        g_cached_name[0] = '\0';
        refresh_name_locked();
    }
    pthread_mutex_unlock(&g_id_lock);
}

void rt_ios_record_steam_identity(uint64_t steam_id, const char *account_name) {
    pthread_mutex_lock(&g_id_lock);
    @autoreleasepool {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        if (steam_id >= 76561197960265728ULL) {
            [ud setObject:@(steam_id) forKey:kSteamIDKey];
            g_cached_steam_id = steam_id;
        }
        if (account_name && *account_name) {
            char clean[64] = "";
            sanitize_name(account_name, clean, sizeof(clean));
            if (clean[0]) {
                [ud setObject:[NSString stringWithUTF8String:clean] forKey:kSteamAccountKey];
            }
        }
        g_cached_name[0] = '\0';
        refresh_name_locked();
    }
    pthread_mutex_unlock(&g_id_lock);
}

#endif
