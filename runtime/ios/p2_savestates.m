// Portal 2 iOS Save States engine: native Source Engine .sav persistence,
// live Metal/OpenGL ES 16:9 JPEG thumbnail capture, and thread-safe command handoff.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#include "game_ios.h"
#include "p2_savestates.h"

static const uint64_t kSteamOfflineID = 76561197960265729ull;
static const int kThumbW = 384;
static const int kThumbH = 216;

// ---- Shared atomic & mutex-protected state ----

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_in_game = 0;
static _Atomic int g_capture_wanted = 0;
static _Atomic int g_op_busy = 0;

static char g_level_name[128] = "";
static char g_pending_cmd[256] = "";
static int  g_has_pending_cmd = 0;

static UIImage *g_captured_image = nil;
static uint64_t g_capture_gen = 0;
static NSMutableArray<void (^)(UIImage *_Nullable)> *g_capture_waiters = nil;

// ---- Path helpers ----

static NSString *documents_dir(void) {
    const char *home = getenv("HOME");
    if (home && *home) {
        return [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"];
    }
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

static NSString *meta_dir(void) {
    const rt_ios_game *game = rt_ios_current_game();
    NSString *gameName = [NSString stringWithUTF8String:(game && game->name) ? game->name : "portal2"];
    NSString *dir = [[documents_dir() stringByAppendingPathComponent:@"savestates"]
                     stringByAppendingPathComponent:gameName];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    return dir;
}

static NSString *slot_save_base_name(int slot) {
    return [NSString stringWithFormat:@"p2_slot_%d", slot];
}

// Portal 2 writes SAVE/<steamid>/p2_slot_N.sav; HL2/Portal 1 write SAVE/p2_slot_N.sav.
static NSArray<NSString *> *candidate_save_dirs(void) {
    const rt_ios_game *game = rt_ios_current_game();
    NSString *userdata = [NSString stringWithUTF8String:(game && game->userdata) ? game->userdata : "portal2-userdata"];
    NSString *mod = [NSString stringWithUTF8String:(game && game->mod) ? game->mod : "portal2"];
    NSString *modRoot = [[documents_dir() stringByAppendingPathComponent:userdata]
                         stringByAppendingPathComponent:mod];
    NSString *steamSub = [NSString stringWithFormat:@"%llu", (unsigned long long)kSteamOfflineID];
    return @[
        [[modRoot stringByAppendingPathComponent:@"SAVE"] stringByAppendingPathComponent:steamSub],
        [[modRoot stringByAppendingPathComponent:@"save"] stringByAppendingPathComponent:steamSub],
        [modRoot stringByAppendingPathComponent:@"SAVE"],
        [modRoot stringByAppendingPathComponent:@"save"],
    ];
}

static NSString *_Nullable find_existing_sav_path(int slot) {
    NSString *filename = [NSString stringWithFormat:@"%@.sav", slot_save_base_name(slot)];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in candidate_save_dirs()) {
        NSString *p = [dir stringByAppendingPathComponent:filename];
        struct stat st;
        if ([fm fileExistsAtPath:p] && stat(p.UTF8String, &st) == 0 && st.st_size > 0) {
            return p;
        }
    }
    return nil;
}

static NSString *_Nullable find_existing_tga_path(int slot) {
    NSString *filename = [NSString stringWithFormat:@"%@.tga", slot_save_base_name(slot)];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in candidate_save_dirs()) {
        NSString *p = [dir stringByAppendingPathComponent:filename];
        struct stat st;
        if ([fm fileExistsAtPath:p] && stat(p.UTF8String, &st) == 0 && st.st_size > 18) {
            return p;
        }
    }
    return nil;
}

static NSString *slot_thumb_path(int slot) {
    return [meta_dir() stringByAppendingPathComponent:[NSString stringWithFormat:@"slot_%d.jpg", slot]];
}

static NSString *slot_meta_path(int slot) {
    return [meta_dir() stringByAppendingPathComponent:[NSString stringWithFormat:@"slot_%d.json", slot]];
}

// ---- Fallback TGA loader (if Source writes p2_slot_N.tga and live capture wasn't available) ----

static UIImage *_Nullable decode_uncompressed_tga(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length < 18) return nil;
    const uint8_t *b = (const uint8_t *)data.bytes;
    uint8_t idLen = b[0], colorMap = b[1], imgType = b[2];
    if (colorMap != 0 || imgType != 2) return nil;
    int w = (int)b[12] | ((int)b[13] << 8);
    int h = (int)b[14] | ((int)b[15] << 8);
    int bpp = b[16];
    int desc = b[17];
    if (w <= 0 || h <= 0 || w > 4096 || h > 4096 || (bpp != 24 && bpp != 32)) return nil;
    int bytesPerPx = bpp / 8;
    size_t offset = 18u + idLen;
    size_t needed = offset + (size_t)w * (size_t)h * (size_t)bytesPerPx;
    if (data.length < needed) return nil;

    uint8_t *rgba = (uint8_t *)malloc((size_t)w * (size_t)h * 4u);
    if (!rgba) return nil;
    BOOL topOrigin = (desc & 0x20) != 0;
    const uint8_t *srcBase = b + offset;
    for (int y = 0; y < h; y++) {
        int sy = topOrigin ? y : (h - 1 - y);
        const uint8_t *srow = srcBase + (size_t)sy * (size_t)w * (size_t)bytesPerPx;
        uint8_t *drow = rgba + (size_t)y * (size_t)w * 4u;
        for (int x = 0; x < w; x++) {
            drow[x * 4 + 0] = srow[x * bytesPerPx + 2];
            drow[x * 4 + 1] = srow[x * bytesPerPx + 1];
            drow[x * 4 + 2] = srow[x * bytesPerPx + 0];
            drow[x * 4 + 3] = (bytesPerPx == 4) ? srow[x * bytesPerPx + 3] : 255;
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, (size_t)w, (size_t)h, 8, (size_t)w * 4u, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    UIImage *img = cg ? [UIImage imageWithCGImage:cg scale:1.0 orientation:UIImageOrientationUp] : nil;
    if (cg) CGImageRelease(cg);
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    free(rgba);
    return img;
}

// ---- Scale & encode 16:9 JPEG thumbnail ----

static UIImage *_Nullable resize_to_16x9_thumb(UIImage *src) {
    if (!src) return nil;
    CGSize target = CGSizeMake(kThumbW, kThumbH);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        CGSize s = src.size;
        if (s.width <= 0 || s.height <= 0) return;
        CGFloat scale = MAX(target.width / s.width, target.height / s.height);
        CGFloat dw = s.width * scale;
        CGFloat dh = s.height * scale;
        CGRect drawRect = CGRectMake((target.width - dw) * 0.5, (target.height - dh) * 0.5, dw, dh);
        [src drawInRect:drawRect];
    }];
}

static void save_slot_metadata_and_thumb(int slot, UIImage *_Nullable frameImg, NSString *levelName) {
    @autoreleasepool {
        UIImage *img = frameImg;
        if (!img) {
            NSString *tga = find_existing_tga_path(slot);
            if (tga) img = decode_uncompressed_tga(tga);
        }
        if (img) {
            UIImage *thumb = resize_to_16x9_thumb(img);
            NSData *jpg = thumb ? UIImageJPEGRepresentation(thumb, 0.86) : nil;
            if (jpg.length > 0) {
                [jpg writeToFile:slot_thumb_path(slot) atomically:YES];
            }
        }
        NSDictionary *meta = @{
            @"timestamp_unix": @((unsigned long long)time(NULL)),
            @"level": levelName ?: @"",
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
        if (json) {
            [json writeToFile:slot_meta_path(slot) atomically:YES];
        }
    }
}

// ---- Guest-thread state & command queue ----

void p2_ss_set_engine_state(int in_game, const char *level_short) {
    atomic_store_explicit(&g_in_game, in_game ? 1 : 0, memory_order_relaxed);
    pthread_mutex_lock(&g_lock);
    if (level_short && *level_short) {
        snprintf(g_level_name, sizeof(g_level_name), "%s", level_short);
    } else if (!in_game) {
        g_level_name[0] = 0;
    }
    pthread_mutex_unlock(&g_lock);
}

int p2_ss_in_game(void) {
    return atomic_load_explicit(&g_in_game, memory_order_relaxed);
}

static void queue_engine_command(const char *cmd) {
    pthread_mutex_lock(&g_lock);
    snprintf(g_pending_cmd, sizeof(g_pending_cmd), "%s", cmd);
    g_has_pending_cmd = 1;
    pthread_mutex_unlock(&g_lock);
}

int p2_ss_poll_pending_command(char *cmd_out, int cmd_cap) {
    if (!cmd_out || cmd_cap <= 1) return 0;
    int got = 0;
    pthread_mutex_lock(&g_lock);
    if (g_has_pending_cmd) {
        snprintf(cmd_out, (size_t)cmd_cap, "%s", g_pending_cmd);
        g_has_pending_cmd = 0;
        g_pending_cmd[0] = 0;
        got = 1;
    }
    pthread_mutex_unlock(&g_lock);
    return got;
}

// ---- Frame capture bridge (called on GL / Metal render thread) ----

int p2_ss_capture_wanted(void) {
    return atomic_load_explicit(&g_capture_wanted, memory_order_acquire);
}

void p2_ss_capture_submit_rgba(const uint8_t *pixels, int width, int height, int stride,
                               int flip_y, int is_bgra) {
    if (!pixels || width <= 0 || height <= 0 || stride < width * 4) {
        atomic_store_explicit(&g_capture_wanted, 0, memory_order_release);
        return;
    }
    // Consume the one-shot request immediately so subsequent frames pay zero cost.
    if (atomic_exchange_explicit(&g_capture_wanted, 0, memory_order_acq_rel) == 0) {
        return;
    }

    // Downsample directly during copy if larger than 960px wide so memory & CPU stay tiny (<1.5ms!).
    int outW = width;
    int outH = height;
    int step = 1;
    while (outW > 960) {
        step *= 2;
        outW = width / step;
        outH = height / step;
    }
    if (outW <= 0 || outH <= 0) return;

    uint8_t *rgba = (uint8_t *)malloc((size_t)outW * (size_t)outH * 4u);
    if (!rgba) return;

    for (int y = 0; y < outH; y++) {
        int sy = flip_y ? (height - 1 - y * step) : (y * step);
        if (sy < 0) sy = 0;
        if (sy >= height) sy = height - 1;
        const uint8_t *srow = pixels + (size_t)sy * (size_t)stride;
        uint8_t *drow = rgba + (size_t)y * (size_t)outW * 4u;
        if (step == 1 && !is_bgra) {
            memcpy(drow, srow, (size_t)outW * 4u);
            // Force opaque alpha so CoreGraphics/Metal never produces transparent thumbnails.
            for (int x = 0; x < outW; x++) drow[x * 4 + 3] = 255;
        } else {
            for (int x = 0; x < outW; x++) {
                int sx = x * step;
                const uint8_t *sp = srow + (size_t)sx * 4u;
                if (is_bgra) {
                    drow[x * 4 + 0] = sp[2];
                    drow[x * 4 + 1] = sp[1];
                    drow[x * 4 + 2] = sp[0];
                    drow[x * 4 + 3] = 255;
                } else {
                    drow[x * 4 + 0] = sp[0];
                    drow[x * 4 + 1] = sp[1];
                    drow[x * 4 + 2] = sp[2];
                    drow[x * 4 + 3] = 255;
                }
            }
        }
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, (size_t)outW, (size_t)outH, 8, (size_t)outW * 4u, cs,
                                             (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGImageRef cg = ctx ? CGBitmapContextCreateImage(ctx) : NULL;
    UIImage *img = cg ? [UIImage imageWithCGImage:cg scale:1.0 orientation:UIImageOrientationUp] : nil;
    if (cg) CGImageRelease(cg);
    if (ctx) CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    free(rgba);

    NSArray<void (^)(UIImage *_Nullable)> *waiters = nil;
    pthread_mutex_lock(&g_lock);
    g_captured_image = img;
    g_capture_gen++;
    if (g_capture_waiters.count > 0) {
        waiters = [g_capture_waiters copy];
        [g_capture_waiters removeAllObjects];
    }
    pthread_mutex_unlock(&g_lock);

    if (waiters.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^cb)(UIImage *_Nullable) in waiters) {
                cb(img);
            }
        });
    }
}

void p2_ss_capture_live_frame(void (^completion)(UIImage *_Nullable image)) {
    if (!completion) return;
    __block BOOL done = NO;
    void (^once)(UIImage *_Nullable) = ^(UIImage *_Nullable img) {
        if (done) return;
        done = YES;
        completion(img);
    };

    pthread_mutex_lock(&g_lock);
    if (!g_capture_waiters) g_capture_waiters = [NSMutableArray array];
    [g_capture_waiters addObject:[once copy]];
    pthread_mutex_unlock(&g_lock);

    atomic_store_explicit(&g_capture_wanted, 1, memory_order_release);

    // Timeout safety (250 ms) in case rendering is paused/backgrounded.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (done) return;
        atomic_store_explicit(&g_capture_wanted, 0, memory_order_release);
        UIImage *fallback = nil;
        pthread_mutex_lock(&g_lock);
        fallback = g_captured_image;
        [g_capture_waiters removeAllObjects];
        pthread_mutex_unlock(&g_lock);
        once(fallback);
    });
}

// ---- Public Slot Management API ----

int p2_ss_list_slots(P2SaveSlotInfo *out, int max_out) {
    if (!out || max_out <= 0) return 0;
    @autoreleasepool {
        int count = max_out < P2_SS_MAX_SLOTS ? max_out : P2_SS_MAX_SLOTS;
        NSFileManager *fm = NSFileManager.defaultManager;
        for (int i = 0; i < count; i++) {
            int slot = i + 1;
            P2SaveSlotInfo *info = &out[i];
            memset(info, 0, sizeof(*info));
            info->slot = slot;

            NSString *sav = find_existing_sav_path(slot);
            if (!sav) continue;

            info->occupied = 1;
            struct stat st;
            uint64_t mtimeSec = 0;
            if (stat(sav.UTF8String, &st) == 0) {
                mtimeSec = (uint64_t)st.st_mtime;
            }

            // Read optional JSON sidecar for accurate timestamp & level name
            NSData *jsonData = [NSData dataWithContentsOfFile:slot_meta_path(slot)];
            NSDictionary *meta = jsonData ? [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil] : nil;
            if ([meta isKindOfClass:NSDictionary.class]) {
                NSNumber *ts = meta[@"timestamp_unix"];
                if ([ts isKindOfClass:NSNumber.class] && ts.unsignedLongLongValue > 0) {
                    info->timestamp_unix = ts.unsignedLongLongValue;
                }
                NSString *lvl = meta[@"level"];
                if ([lvl isKindOfClass:NSString.class] && lvl.length > 0) {
                    snprintf(info->level_name, sizeof(info->level_name), "%s", lvl.UTF8String);
                }
            }
            if (info->timestamp_unix == 0) {
                info->timestamp_unix = mtimeSec;
            }

            NSString *thumb = slot_thumb_path(slot);
            if ([fm fileExistsAtPath:thumb]) {
                snprintf(info->thumb_path, sizeof(info->thumb_path), "%s", thumb.UTF8String);
            }
        }
        return count;
    }
}

static void finish_op_on_main(int slot, int is_load, int ok, NSString *msg, P2SaveStateCallback cb, void *user) {
    atomic_store_explicit(&g_op_busy, 0, memory_order_release);
    if (!cb) return;
    NSString *copy = [msg copy] ?: (ok ? @"Done" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        cb(slot, is_load, ok, copy.UTF8String, user);
    });
}

static void backdate_existing_sav(int slot) {
    NSString *existing = find_existing_sav_path(slot);
    if (!existing) return;
    struct stat st;
    if (stat(existing.UTF8String, &st) != 0) return;
    struct timeval tv[2];
    tv[0].tv_sec = st.st_atime > 10 ? st.st_atime - 10 : 0;
    tv[0].tv_usec = 0;
    tv[1].tv_sec = st.st_mtime > 10 ? st.st_mtime - 10 : 0;
    tv[1].tv_usec = 0;
    utimes(existing.UTF8String, tv);
}

int p2_ss_request_save(int slot, P2SaveStateCallback cb, void *user) {
    if (slot < 1 || slot > P2_SS_MAX_SLOTS) return 0;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_op_busy, &expected, 1,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return 0;
    }

    if (!p2_ss_in_game()) {
        finish_op_on_main(slot, 0, 0, @"Enter a chamber to save", cb, user);
        return 1;
    }

    // Snapshot level name before save
    char lvlBuf[128] = "";
    pthread_mutex_lock(&g_lock);
    snprintf(lvlBuf, sizeof(lvlBuf), "%s", g_level_name);
    pthread_mutex_unlock(&g_lock);
    NSString *levelName = [NSString stringWithUTF8String:lvlBuf];

    // Capture a live frame first, then trigger Source Engine's native `save p2_slot_N`
    // and verify the .sav file actually updated on disk!
    p2_ss_capture_live_frame(^(UIImage *_Nullable captured) {
        // Backdate any pre-existing .sav by 10s so a fresh write is unambiguously detected.
        backdate_existing_sav(slot);
        time_t thresholdSec = time(NULL) - 3;

        char cmd[128];
        snprintf(cmd, sizeof(cmd), "save %s", slot_save_base_name(slot).UTF8String);
        fprintf(stderr, "[ios] savestates: requesting '%s'\n", cmd);
        queue_engine_command(cmd);

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSString *writtenPath = nil;
                for (int attempt = 0; attempt < 60; attempt++) {
                    usleep(50000); // 50 ms polling up to 3.0 s
                    NSString *cand = find_existing_sav_path(slot);
                    if (cand) {
                        struct stat st;
                        if (stat(cand.UTF8String, &st) == 0 && st.st_size > 0 && st.st_mtime >= thresholdSec) {
                            // Brief extra settle so Source finishes closing the file handle cleanly.
                            usleep(40000);
                            writtenPath = cand;
                            break;
                        }
                    }
                }

                if (writtenPath) {
                    save_slot_metadata_and_thumb(slot, captured, levelName);
                    fprintf(stderr, "[ios] savestates: saved slot %d -> %s\n", slot, writtenPath.UTF8String);
                    finish_op_on_main(slot, 0, 1, @"Saved", cb, user);
                } else {
                    fprintf(stderr, "[ios] savestates: save timed out for slot %d\n", slot);
                    finish_op_on_main(slot, 0, 0, @"Cannot save right now", cb, user);
                }
            }
        });
    });
    return 1;
}

int p2_ss_request_load(int slot, P2SaveStateCallback cb, void *user) {
    if (slot < 1 || slot > P2_SS_MAX_SLOTS) return 0;
    if (!find_existing_sav_path(slot)) return 0;

    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_op_busy, &expected, 1,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return 0;
    }

    char cmd[128];
    snprintf(cmd, sizeof(cmd), "load %s", slot_save_base_name(slot).UTF8String);
    fprintf(stderr, "[ios] savestates: requesting '%s'\n", cmd);
    queue_engine_command(cmd);

    // Wait briefly for the guest thread to dequeue the command so the caller knows
    // Source Engine has started restoring the state.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int attempt = 0; attempt < 30; attempt++) {
            pthread_mutex_lock(&g_lock);
            int stillPending = g_has_pending_cmd;
            pthread_mutex_unlock(&g_lock);
            if (!stillPending) break;
            usleep(16000);
        }
        finish_op_on_main(slot, 1, 1, @"Loaded", cb, user);
    });
    return 1;
}

int p2_ss_delete_slot(int slot) {
    if (slot < 1 || slot > P2_SS_MAX_SLOTS) return 0;
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = slot_save_base_name(slot);
        NSArray<NSString *> *exts = @[@"sav", @"tga", @"hl1", @"hl2", @"hl3"];
        for (NSString *dir in candidate_save_dirs()) {
            for (NSString *ext in exts) {
                NSString *p = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", base, ext]];
                if ([fm fileExistsAtPath:p]) {
                    [fm removeItemAtPath:p error:nil];
                }
            }
        }
        [fm removeItemAtPath:slot_thumb_path(slot) error:nil];
        [fm removeItemAtPath:slot_meta_path(slot) error:nil];
        fprintf(stderr, "[ios] savestates: deleted slot %d\n", slot);
        return 1;
    }
}

#endif // TARGET_OS_IPHONE
