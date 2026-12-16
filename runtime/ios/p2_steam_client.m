// Native iOS Steam3 authentication, Portal 2 (AppID 620) ownership verification,
// CDN depot downloader (game data + Linux depot 661), and automatic on-device ELF prep.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "p2_steam_client.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include "game_ios.h"
#include "l4d2_identity.h"
#include "p2_elfprep.h"
#include "p2_steam_proto.h"

static uint64_t extract_steamid_from_jwt(NSString *_Nullable jwt) {
    if (!jwt.length) return 0;
    NSArray<NSString *> *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count < 2) return 0;
    NSMutableString *b64 = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                                      stringByReplacingOccurrencesOfString:@"_" withString:@"/"].mutableCopy;
    while (b64.length % 4 != 0) [b64 appendString:@"="];
    NSData *payload = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!payload.length) return 0;
    id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return 0;
    id sub = obj[@"sub"];
    if (!sub) return 0;
    NSString *subStr = [NSString stringWithFormat:@"%@", sub];
    return strtoull(subStr.UTF8String, NULL, 10);
}

static NSData *_Nullable gunzip_nsdata(NSData *src) {
    if (!src.length) return nil;
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit2(&zs, 16 + MAX_WBITS) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:MAX((NSUInteger)65536, src.length * 4)];
    zs.next_in = (Bytef *)src.bytes;
    zs.avail_in = (uInt)src.length;
    for (;;) {
        if (zs.total_out >= out.length) [out increaseLengthBy:out.length];
        zs.next_out = (Bytef *)out.mutableBytes + zs.total_out;
        zs.avail_out = (uInt)(out.length - zs.total_out);
        int rc = inflate(&zs, Z_NO_FLUSH);
        if (rc == Z_STREAM_END) break;
        if (rc != Z_OK) { inflateEnd(&zs); return nil; }
    }
    out.length = (NSUInteger)zs.total_out;
    inflateEnd(&zs);
    return out;
}

static NSString *const kP2SteamErrorDomain = @"P2SteamClient";

typedef struct {
    const char *game_id;
    const char *display_name;
    uint32_t app_id;
    uint32_t linux_depot_id;
    uint64_t linux_manifest_gid;
} SteamGameMeta;

static const SteamGameMeta *current_steam_game(void) {
    static const SteamGameMeta kPortal2 = {
        "portal2", "Portal 2", 620u, 661u, 8940703274703023246ULL
    };
    static const SteamGameMeta kL4D2 = {
        "l4d2", "Left 4 Dead 2", 550u, 554u, 6727840828467256899ULL
    };
    const rt_ios_game *g = rt_ios_current_game();
    if (g && !strcmp(g->name, "l4d2")) return &kL4D2;
    return &kPortal2;
}

@implementation P2SteamAuthChallenge
@end

@implementation P2SteamDownloadProgress
@end

static NSError *steam_error(NSInteger code, NSString *msg) {
    return [NSError errorWithDomain:kP2SteamErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"Steam error"}];
}

static NSString *url_encode_form(NSString *s) {
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-._~"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSString *hex_sha1(const uint8_t sha[20]) {
    static const char kHex[] = "0123456789abcdef";
    char buf[41];
    for (int i = 0; i < 20; ++i) {
        buf[i * 2] = kHex[(sha[i] >> 4) & 0xf];
        buf[i * 2 + 1] = kHex[sha[i] & 0xf];
    }
    buf[40] = '\0';
    return [NSString stringWithUTF8String:buf];
}

static BOOL file_matches_sha1(NSString *path, uint64_t expectedSize, const uint8_t expectedSha[20]) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if ((uint64_t)st.st_size != expectedSize) return NO;
    // Empty expected SHA means no hash recorded; accept matching size
    int all_zero = 1;
    for (int i = 0; i < 20; ++i) if (expectedSha[i] != 0) { all_zero = 0; break; }
    if (all_zero) return YES;

    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);
    uint8_t buf[65536];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        CC_SHA1_Update(&ctx, buf, (CC_LONG)n);
    }
    close(fd);
    if (n < 0) return NO;
    uint8_t digest[20];
    CC_SHA1_Final(digest, &ctx);
    return memcmp(digest, expectedSha, 20) == 0;
}

static BOOL should_keep_game_file(const char *rel_path) {
    // Keep the exact game data trees needed on iOS (matching tools/games.py ios_data)
    // and skip multi-GB optional soundtrack / authoring SDK / Windows & macOS-only payloads.
    const SteamGameMeta *gm = current_steam_game();
    if (!strcmp(gm->game_id, "l4d2")) {
        // Keep left4dead2/bin/client.dll for multiplayer CL_CheckCRCs (matches runtime/paths.c),
        // skip all other Windows/macOS binaries (.dll/.exe/.pdb/.dylib), macOS QuickTime .mov
        // duplicates (~442 MB), and intro/upsell videos skipped by -novid (~338 MB) while keeping
        // all animated main menu l4d2_background01..05.bik videos.
        if (strcasecmp(rel_path, "left4dead2/bin/client.dll") == 0) return YES;
        size_t len = strlen(rel_path);
        if (len > 4 && (!strcasecmp(rel_path + len - 4, ".dll") ||
                        !strcasecmp(rel_path + len - 4, ".exe") ||
                        !strcasecmp(rel_path + len - 4, ".pdb") ||
                        !strcasecmp(rel_path + len - 4, ".dylib") ||
                        !strcasecmp(rel_path + len - 4, ".mov"))) {
            return NO;
        }
        if (strcasecmp(rel_path, "left4dead2/media/l4d2_intro.bik") == 0 ||
            strcasecmp(rel_path, "left4dead2/media/l4d2_upsell.bik") == 0 ||
            strcasecmp(rel_path, "left4dead2/media/valve.bik") == 0 ||
            strcasecmp(rel_path, "left4dead2/media/valve_xbox_legals.bik") == 0) {
            return NO;
        }
        static const char *const kL4D2Prefixes[] = {
            "bin/", "platform/", "update/", "hl2/",
            "left4dead2/", "left4dead2_dlc1/", "left4dead2_dlc2/", "left4dead2_dlc3/",
        };
        for (size_t i = 0; i < sizeof(kL4D2Prefixes) / sizeof(*kL4D2Prefixes); ++i) {
            if (strncasecmp(rel_path, kL4D2Prefixes[i], strlen(kL4D2Prefixes[i])) == 0) return YES;
        }
        return NO;
    }
    static const char *const kPrefixes[] = {
        "bin/", "platform/", "update/", "portal2/", "portal2_dlc1/", "portal2_dlc2/",
    };
    for (size_t i = 0; i < sizeof(kPrefixes) / sizeof(*kPrefixes); ++i) {
        if (strncasecmp(rel_path, kPrefixes[i], strlen(kPrefixes[i])) == 0) return YES;
    }
    return NO;
}

static NSString *eresult_message(int32_t eresult) {
    NSString *title = [NSString stringWithUTF8String:current_steam_game()->display_name];
    switch (eresult) {
        case 5:  return @"Invalid Steam username or password.";
        case 15: return [NSString stringWithFormat:@"%@ was not found in this Steam account's library.", title];
        case 18: return @"Steam account not found.";
        case 20: return @"Steam service temporarily unavailable. Please try again.";
        case 63: return @"Steam Guard verification required.";
        case 65: return @"Invalid Steam Guard code. Please check and try again.";
        case 84: return @"Too many Steam login attempts. Please wait a few minutes and try again.";
        case 85: return @"Steam Guard Mobile Authenticator code required.";
        case 88: return @"Two-factor code mismatch. Please try again.";
        default: return [NSString stringWithFormat:@"Steam returned error code %d.", (int)eresult];
    }
}

// ============================================================================
// High-Speed Hybrid Foreground + True iOS Background (nsurlsessiond) Engine
// ============================================================================

#define P2_PLAN_MAGIC 0x5032444Cu
#define P2_PLAN_VERSION 1u
#define P2_FD_CACHE_SLOTS 48
#define P2_FG_WINDOW 64
#define P2_BG_WINDOW 200
#define P2_MAX_CHUNK_ATTEMPTS 8

enum {
    P2_CHUNK_PENDING = 0,
    P2_CHUNK_IN_FG   = 1,
    P2_CHUNK_IN_BG   = 2,
    P2_CHUNK_DONE    = 3,
};

typedef struct {
    uint32_t depot_id;
    uint8_t is_linux;
    uint8_t pad[3];
    uint8_t key[32];
} P2PlanDepot;

typedef struct {
    uint32_t depot_idx;
    uint32_t total_chunks;
    uint32_t remaining_chunks;
    uint64_t file_size;
    uint8_t is_linux;
    uint8_t sha_content[20];
    char *rel_path;
    char *dst_path;
    char *part_path;
} P2PlanFile;

typedef struct {
    uint32_t file_idx;
    uint32_t depot_idx;
    uint64_t offset;
    uint32_t cb_original;
    uint32_t cb_compressed;
    uint8_t sha[20];
} P2PlanChunk;

typedef struct {
    int fd;
    uint32_t file_idx;
    int ref_count;
    uint64_t last_use;
} P2FdSlot;

typedef struct {
    CFAbsoluteTime t;
    uint64_t bytes;
} P2SpeedSample;

static NSString *bg_session_identifier(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (!bid.length) bid = @"com.nicholasdominici.l4d2";
    return [bid stringByAppendingString:@".steam.bgdownload"];
}

static NSString *default_documents_dir(void) {
    const char *home = getenv("HOME");
    if (home && *home) {
        return [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"];
    }
    return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject] ?: NSHomeDirectory();
}

static NSString *plan_file_path(NSString *docs)     { return [docs stringByAppendingPathComponent:@".p2_steam_plan_v1.bin"]; }
static NSString *bits_file_path(NSString *docs)     { return [docs stringByAppendingPathComponent:@".p2_steam_done_v1.bits"]; }
static NSString *verified_file_path(NSString *docs) { return [docs stringByAppendingPathComponent:@".p2_steam_verified_v1.plist"]; }

static inline BOOL bit_is_set(const uint8_t *bits, uint32_t idx) {
    return bits && ((bits[idx >> 3] >> (idx & 7u)) & 1u) != 0;
}
static inline void bit_set(uint8_t *bits, uint32_t idx) {
    if (bits) bits[idx >> 3] |= (uint8_t)(1u << (idx & 7u));
}

static void write_u16(NSMutableData *d, uint16_t v) { [d appendBytes:&v length:2]; }
static void write_u32(NSMutableData *d, uint32_t v) { [d appendBytes:&v length:4]; }
static void write_u64(NSMutableData *d, uint64_t v) { [d appendBytes:&v length:8]; }

static BOOL read_bytes(const uint8_t **p, const uint8_t *end, void *dst, size_t n) {
    if ((size_t)(end - *p) < n) return NO;
    memcpy(dst, *p, n);
    *p += n;
    return YES;
}
static BOOL read_u16(const uint8_t **p, const uint8_t *end, uint16_t *v) { return read_bytes(p, end, v, 2); }
static BOOL read_u32(const uint8_t **p, const uint8_t *end, uint32_t *v) { return read_bytes(p, end, v, 4); }
static BOOL read_u64(const uint8_t **p, const uint8_t *end, uint64_t *v) { return read_bytes(p, end, v, 8); }

@interface P2SteamDownloadEngine : NSObject <NSURLSessionDownloadDelegate>
+ (instancetype)shared;
- (BOOL)isActive;
- (BOOL)hasPendingPlanInDocuments:(NSString *)docs;
- (void)attachProgress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
            completion:(void (^_Nullable)(NSError *_Nullable))completionBlock;
- (void)detachCallbacks;
- (void)startWithDocuments:(NSString *)docs
                    gameID:(NSString *)gameID
                 gameTitle:(NSString *)gameTitle
                  cdnHosts:(NSArray<NSString *> *)cdnHosts
                    depots:(const P2PlanDepot *)depots
                depotCount:(uint32_t)depotCount
                     files:(P2PlanFile *)files
                 fileCount:(uint32_t)fileCount
                    chunks:(P2PlanChunk *)chunks
                chunkCount:(uint32_t)chunkCount
           grandTotalBytes:(uint64_t)grandTotal
            gameTotalBytes:(uint64_t)gameTotal
           linuxTotalBytes:(uint64_t)linuxTotal
          initialBytesDone:(uint64_t)initDone
      initialGameBytesDone:(uint64_t)initGameDone
     initialLinuxBytesDone:(uint64_t)initLinuxDone
                  progress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
                completion:(void (^_Nullable)(NSError *_Nullable))completionBlock;
- (BOOL)resumeFromDocuments:(NSString *)docs
                   progress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
                 completion:(void (^_Nullable)(NSError *_Nullable))completionBlock;
- (void)cancelAndClearPlan:(BOOL)clearPlan;
- (void)handleBackgroundSessionIdentifier:(NSString *)identifier
                        completionHandler:(void (^)(void))completionHandler;
@end

static _Atomic int g_app_in_background = 0;

@implementation P2SteamDownloadEngine {
    NSLock *_lock;
    NSLock *_fdLock;
    NSLock *_dirLock;
    NSMutableSet<NSString *> *_createdDirs;
    NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *_verifiedCache;

    NSURLSession *_fgSession;
    NSURLSession *_bgSession;
    NSOperationQueue *_bgDelegateQueue;
    dispatch_queue_t _cpuQueue;
    dispatch_semaphore_t _cpuSemFg;
    dispatch_semaphore_t _cpuSemBg;
    dispatch_group_t _ioGroup;

    // Active plan state (protected by _lock)
    BOOL _active;
    BOOL _cancelled;
    BOOL _finalizing;
    BOOL _failed;
    BOOL _inBackgroundMode;
    BOOL _reconcilingBgTasks;
    NSError *_firstError;
    NSString *_documentsDir;
    NSString *_gameID;
    NSString *_gameTitle;
    NSArray<NSString *> *_cdnHosts;

    P2PlanDepot *_depots;
    uint32_t _depotCount;
    P2PlanFile *_files;
    uint32_t _fileCount;
    P2PlanChunk *_chunks;
    uint32_t _chunkCount;

    uint8_t *_chunkState;
    uint8_t *_chunkAttempts;
    uint8_t *_doneBits;
    size_t _doneBitsLen;
    uint32_t _chunksRemaining;
    uint32_t _scanCursor;
    uint32_t _fgInFlight;
    uint32_t _bgInFlight;
    uint32_t _dirtyDoneCount;
    CFAbsoluteTime _lastBitsSave;
    CFAbsoluteTime _lastProgressEmit;

    uint64_t _grandTotalBytes;
    uint64_t _gameTotalBytes;
    uint64_t _linuxTotalBytes;
    uint64_t _initialBytesDone;
    uint64_t _initialGameBytesDone;
    uint64_t _initialLinuxBytesDone;
    uint64_t _bytesDone;
    uint64_t _gameBytesDone;
    uint64_t _linuxBytesDone;

    // Rolling 3-second throughput window
    P2SpeedSample _speedRing[128];
    int _speedHead;
    int _speedCount;

    P2FdSlot _fdSlots[P2_FD_CACHE_SLOTS];
    uint64_t _fdClock;

    UIBackgroundTaskIdentifier _bgTaskID;
    void (^_bgSessionCompletionHandler)(void);
    void (^_progressBlock)(P2SteamDownloadProgress *);
    void (^_completionBlock)(NSError *_Nullable);
}

+ (instancetype)shared {
    static P2SteamDownloadEngine *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[P2SteamDownloadEngine alloc] init]; });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [NSLock new];
        _fdLock = [NSLock new];
        _dirLock = [NSLock new];
        _createdDirs = [NSMutableSet new];
        _bgTaskID = UIBackgroundTaskInvalid;
        _ioGroup = dispatch_group_create();
        _cpuQueue = dispatch_queue_create("com.l4d2.steam.decrypt", DISPATCH_QUEUE_CONCURRENT);
        _cpuSemFg = dispatch_semaphore_create(6);
        _cpuSemBg = dispatch_semaphore_create(2);
        for (int i = 0; i < P2_FD_CACHE_SLOTS; ++i) {
            _fdSlots[i].fd = -1;
            _fdSlots[i].file_idx = UINT32_MAX;
        }

        _bgDelegateQueue = [NSOperationQueue new];
        _bgDelegateQueue.name = @"com.l4d2.steam.bgdelegate";
        _bgDelegateQueue.maxConcurrentOperationCount = 4;

        [self recreateForegroundSession];
        [self ensureBackgroundSession];

        if ([NSThread isMainThread]) {
            atomic_store(&g_app_in_background,
                         UIApplication.sharedApplication.applicationState == UIApplicationStateBackground ? 1 : 0);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                atomic_store(&g_app_in_background,
                             UIApplication.sharedApplication.applicationState == UIApplicationStateBackground ? 1 : 0);
            });
        }

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(appDidEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(appWillEnterForeground)
                   name:UIApplicationWillEnterForegroundNotification object:nil];
        [nc addObserver:self selector:@selector(appDidBecomeActive)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}

- (void)recreateForegroundSession {
    NSURLSessionConfiguration *fg = [NSURLSessionConfiguration defaultSessionConfiguration];
    fg.URLCache = nil;
    fg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    fg.HTTPMaximumConnectionsPerHost = 16;
    fg.timeoutIntervalForRequest = 30;
    fg.timeoutIntervalForResource = 120;
    fg.allowsCellularAccess = YES;
    fg.allowsExpensiveNetworkAccess = YES;
    fg.allowsConstrainedNetworkAccess = YES;
    _fgSession = [NSURLSession sessionWithConfiguration:fg];
}

- (void)ensureBackgroundSession {
    if (_bgSession) return;
    NSURLSessionConfiguration *bg =
        [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:bg_session_identifier()];
    bg.discretionary = NO;
    bg.sessionSendsLaunchEvents = YES;
    bg.shouldUseExtendedBackgroundIdleMode = YES;
    bg.HTTPMaximumConnectionsPerHost = 16;
    bg.timeoutIntervalForRequest = 45;
    bg.timeoutIntervalForResource = 12 * 3600;
    bg.allowsCellularAccess = YES;
    bg.allowsExpensiveNetworkAccess = YES;
    bg.allowsConstrainedNetworkAccess = YES;
    _bgSession = [NSURLSession sessionWithConfiguration:bg delegate:self delegateQueue:_bgDelegateQueue];
}

- (void)setIdleTimerDisabled:(BOOL)disabled {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = disabled;
    });
}

- (void)requestNotificationPermission {
    dispatch_async(dispatch_get_main_queue(), ^{
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                              completionHandler:^(BOOL granted, NSError *error) {
            (void)granted; (void)error;
        }];
    });
}

- (void)postReadyNotificationForTitle:(NSString *)title {
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = [NSString stringWithFormat:@"%@ Ready to Play", title ?: @"Left 4 Dead 2"];
    content.body = @"Game files and Linux runtime finished downloading in the background. Tap to launch!";
    content.sound = UNNotificationSound.defaultSound;
    UNTimeIntervalNotificationTrigger *trig = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:0.5 repeats:NO];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:@"p2.steam.download.ready"
                                                                      content:content
                                                                      trigger:trig];
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:req withCompletionHandler:nil];
}

- (BOOL)isActive {
    [_lock lock];
    BOOL a = _active;
    [_lock unlock];
    return a;
}

- (BOOL)hasPendingPlanInDocuments:(NSString *)docs {
    if (!docs.length) return NO;
    return [NSFileManager.defaultManager fileExistsAtPath:plan_file_path(docs)];
}

- (void)attachProgress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
            completion:(void (^_Nullable)(NSError *_Nullable))completionBlock {
    [_lock lock];
    if (progressBlock) _progressBlock = [progressBlock copy];
    if (completionBlock) _completionBlock = [completionBlock copy];
    [_lock unlock];
}

- (void)detachCallbacks {
    [_lock lock];
    _progressBlock = nil;
    _completionBlock = nil;
    [_lock unlock];
}

- (void)freePlanLocked {
    [self closeAllFds];
    free(_depots); _depots = NULL; _depotCount = 0;
    if (_files) {
        for (uint32_t i = 0; i < _fileCount; ++i) {
            free(_files[i].rel_path);
            free(_files[i].dst_path);
            free(_files[i].part_path);
        }
        free(_files);
        _files = NULL;
    }
    _fileCount = 0;
    free(_chunks); _chunks = NULL; _chunkCount = 0;
    free(_chunkState); _chunkState = NULL;
    free(_chunkAttempts); _chunkAttempts = NULL;
    free(_doneBits); _doneBits = NULL; _doneBitsLen = 0;
    _chunksRemaining = 0;
    _scanCursor = 0;
    _fgInFlight = 0;
    _bgInFlight = 0;
    _speedHead = 0;
    _speedCount = 0;
    [_dirLock lock];
    [_createdDirs removeAllObjects];
    [_dirLock unlock];
}

// ---- Bounded LRU FD cache for parallel multi-chunk writes ----

- (void)ensureParentDirForPath:(const char *)fullPath {
    if (!fullPath) return;
    NSString *dir = [[NSString stringWithUTF8String:fullPath] stringByDeletingLastPathComponent];
    if (!dir.length) return;
    [_dirLock lock];
    BOOL seen = [_createdDirs containsObject:dir];
    if (!seen) [_createdDirs addObject:dir];
    [_dirLock unlock];
    if (!seen) {
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    }
}

- (int)acquireFdForFileIndex:(uint32_t)fi partPath:(const char *)partPath fileSize:(uint64_t)fileSize {
    [self ensureParentDirForPath:partPath];
    [_fdLock lock];
    uint64_t now = ++_fdClock;
    int freeSlot = -1;
    int victimSlot = -1;
    uint64_t oldest = UINT64_MAX;
    for (int i = 0; i < P2_FD_CACHE_SLOTS; ++i) {
        if (_fdSlots[i].fd >= 0 && _fdSlots[i].file_idx == fi) {
            _fdSlots[i].ref_count++;
            _fdSlots[i].last_use = now;
            int fd = _fdSlots[i].fd;
            [_fdLock unlock];
            return fd;
        }
        if (_fdSlots[i].fd < 0 && freeSlot < 0) {
            freeSlot = i;
        } else if (_fdSlots[i].fd >= 0 && _fdSlots[i].ref_count == 0 && _fdSlots[i].last_use < oldest) {
            oldest = _fdSlots[i].last_use;
            victimSlot = i;
        }
    }
    int slot = freeSlot >= 0 ? freeSlot : victimSlot;
    if (slot >= 0 && _fdSlots[slot].fd >= 0) {
        close(_fdSlots[slot].fd);
        _fdSlots[slot].fd = -1;
        _fdSlots[slot].file_idx = UINT32_MAX;
        _fdSlots[slot].ref_count = 0;
    }
    int fd = open(partPath, O_CREAT | O_RDWR, 0644);
    if (fd >= 0 && fileSize > 0) {
        struct stat st;
        if (fstat(fd, &st) == 0 && (uint64_t)st.st_size != fileSize) {
            (void)ftruncate(fd, (off_t)fileSize);
        }
    }
    if (fd >= 0 && slot >= 0) {
        _fdSlots[slot].fd = fd;
        _fdSlots[slot].file_idx = fi;
        _fdSlots[slot].ref_count = 1;
        _fdSlots[slot].last_use = now;
        [_fdLock unlock];
        return fd;
    }
    [_fdLock unlock];
    // Overflow fallback: caller will close if not cached (track via negative return? No: rare since 48 slots >= 48 fg workers).
    return fd;
}

- (void)releaseFd:(int)fd forFileIndex:(uint32_t)fi {
    if (fd < 0) return;
    BOOL cached = NO;
    [_fdLock lock];
    for (int i = 0; i < P2_FD_CACHE_SLOTS; ++i) {
        if (_fdSlots[i].fd == fd && _fdSlots[i].file_idx == fi) {
            if (_fdSlots[i].ref_count > 0) _fdSlots[i].ref_count--;
            cached = YES;
            break;
        }
    }
    [_fdLock unlock];
    if (!cached) close(fd);
}

- (void)closeFdForFileIndex:(uint32_t)fi {
    [_fdLock lock];
    for (int i = 0; i < P2_FD_CACHE_SLOTS; ++i) {
        if (_fdSlots[i].fd >= 0 && _fdSlots[i].file_idx == fi) {
            close(_fdSlots[i].fd);
            _fdSlots[i].fd = -1;
            _fdSlots[i].file_idx = UINT32_MAX;
            _fdSlots[i].ref_count = 0;
            break;
        }
    }
    [_fdLock unlock];
}

- (void)closeAllFds {
    [_fdLock lock];
    for (int i = 0; i < P2_FD_CACHE_SLOTS; ++i) {
        if (_fdSlots[i].fd >= 0) {
            close(_fdSlots[i].fd);
            _fdSlots[i].fd = -1;
            _fdSlots[i].file_idx = UINT32_MAX;
            _fdSlots[i].ref_count = 0;
        }
    }
    [_fdLock unlock];
}

// ---- Plan & Bitset Persistence ----

- (void)savePlanLocked {
    if (!_documentsDir.length) return;
    NSMutableData *d = [NSMutableData dataWithCapacity:(NSUInteger)(4096 + _chunkCount * 44)];
    write_u32(d, P2_PLAN_MAGIC);
    write_u32(d, P2_PLAN_VERSION);
    char gid[32] = {0}, gtitle[64] = {0};
    snprintf(gid, sizeof(gid), "%s", _gameID.UTF8String ?: "l4d2");
    snprintf(gtitle, sizeof(gtitle), "%s", _gameTitle.UTF8String ?: "Left 4 Dead 2");
    [d appendBytes:gid length:sizeof(gid)];
    [d appendBytes:gtitle length:sizeof(gtitle)];
    write_u64(d, _grandTotalBytes);
    write_u64(d, _gameTotalBytes);
    write_u64(d, _linuxTotalBytes);
    write_u64(d, _initialBytesDone);
    write_u64(d, _initialGameBytesDone);
    write_u64(d, _initialLinuxBytesDone);
    write_u32(d, (uint32_t)_cdnHosts.count);
    write_u32(d, _depotCount);
    write_u32(d, _fileCount);
    write_u32(d, _chunkCount);

    for (NSString *h in _cdnHosts) {
        const char *u = h.UTF8String ?: "";
        uint16_t l = (uint16_t)MIN((size_t)UINT16_MAX, strlen(u));
        write_u16(d, l);
        [d appendBytes:u length:l];
    }
    if (_depotCount) [d appendBytes:_depots length:_depotCount * sizeof(P2PlanDepot)];
    for (uint32_t i = 0; i < _fileCount; ++i) {
        const P2PlanFile *f = &_files[i];
        write_u32(d, f->depot_idx);
        write_u32(d, f->total_chunks);
        write_u64(d, f->file_size);
        [d appendBytes:&f->is_linux length:1];
        [d appendBytes:f->sha_content length:20];
        uint16_t rlen = (uint16_t)MIN((size_t)UINT16_MAX, strlen(f->rel_path ?: ""));
        write_u16(d, rlen);
        [d appendBytes:f->rel_path length:rlen];
    }
    if (_chunkCount) [d appendBytes:_chunks length:_chunkCount * sizeof(P2PlanChunk)];
    [d writeToFile:plan_file_path(_documentsDir) atomically:YES];
    [self saveBitsetLocked];
}

- (void)saveBitsetLocked {
    if (!_documentsDir.length || !_doneBits || !_doneBitsLen) return;
    NSData *bd = [NSData dataWithBytes:_doneBits length:_doneBitsLen];
    [bd writeToFile:bits_file_path(_documentsDir) atomically:YES];
    _dirtyDoneCount = 0;
    _lastBitsSave = CFAbsoluteTimeGetCurrent();
}

- (void)saveVerifiedCache {
    if (!_documentsDir.length) return;
    NSDictionary *snap = nil;
    [_lock lock];
    snap = [_verifiedCache copy];
    [_lock unlock];
    if (snap.count) {
        NSData *plist = [NSPropertyListSerialization dataWithPropertyList:snap
                                                                   format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0
                                                                    error:nil];
        if (plist) [plist writeToFile:verified_file_path(_documentsDir) atomically:YES];
    }
}

- (void)removePlanFilesForDocuments:(NSString *)docs {
    if (!docs.length) return;
    [NSFileManager.defaultManager removeItemAtPath:plan_file_path(docs) error:nil];
    [NSFileManager.defaultManager removeItemAtPath:bits_file_path(docs) error:nil];
}

- (BOOL)loadPlanLockedFromDocuments:(NSString *)docs {
    NSData *d = [NSData dataWithContentsOfFile:plan_file_path(docs)];
    if (!d.length) return NO;
    const uint8_t *p = (const uint8_t *)d.bytes;
    const uint8_t *end = p + d.length;
    uint32_t magic = 0, ver = 0;
    if (!read_u32(&p, end, &magic) || !read_u32(&p, end, &ver) ||
        magic != P2_PLAN_MAGIC || ver != P2_PLAN_VERSION) return NO;

    char gid[32] = {0}, gtitle[64] = {0};
    if (!read_bytes(&p, end, gid, sizeof(gid)) || !read_bytes(&p, end, gtitle, sizeof(gtitle))) return NO;
    gid[31] = '\0'; gtitle[63] = '\0';

    uint64_t gTotal = 0, gmTotal = 0, lnTotal = 0, iDone = 0, iGame = 0, iLinux = 0;
    uint32_t hCnt = 0, dCnt = 0, fCnt = 0, cCnt = 0;
    if (!read_u64(&p, end, &gTotal) || !read_u64(&p, end, &gmTotal) || !read_u64(&p, end, &lnTotal) ||
        !read_u64(&p, end, &iDone) || !read_u64(&p, end, &iGame) || !read_u64(&p, end, &iLinux) ||
        !read_u32(&p, end, &hCnt) || !read_u32(&p, end, &dCnt) || !read_u32(&p, end, &fCnt) || !read_u32(&p, end, &cCnt)) {
        return NO;
    }
    if (hCnt == 0 || hCnt > 64 || dCnt == 0 || dCnt > 64 || fCnt > 500000 || cCnt > 2000000) return NO;

    NSMutableArray<NSString *> *hosts = [NSMutableArray arrayWithCapacity:hCnt];
    for (uint32_t i = 0; i < hCnt; ++i) {
        uint16_t l = 0;
        if (!read_u16(&p, end, &l) || (size_t)(end - p) < l) return NO;
        NSString *s = [[NSString alloc] initWithBytes:p length:l encoding:NSUTF8StringEncoding];
        p += l;
        if (s.length) [hosts addObject:s];
    }
    if (!hosts.count) return NO;

    P2PlanDepot *depots = calloc(dCnt, sizeof(P2PlanDepot));
    P2PlanFile *files = calloc(MAX(1u, fCnt), sizeof(P2PlanFile));
    P2PlanChunk *chunks = calloc(MAX(1u, cCnt), sizeof(P2PlanChunk));
    if (!depots || !files || !chunks) { free(depots); free(files); free(chunks); return NO; }

    BOOL ok = read_bytes(&p, end, depots, dCnt * sizeof(P2PlanDepot));
    NSString *gameDir = [docs stringByAppendingPathComponent:@"game"];
    NSString *linuxDir = [docs stringByAppendingPathComponent:@"linux"];
    for (uint32_t i = 0; ok && i < fCnt; ++i) {
        P2PlanFile *f = &files[i];
        uint16_t rlen = 0;
        ok = read_u32(&p, end, &f->depot_idx) &&
             read_u32(&p, end, &f->total_chunks) &&
             read_u64(&p, end, &f->file_size) &&
             read_bytes(&p, end, &f->is_linux, 1) &&
             read_bytes(&p, end, f->sha_content, 20) &&
             read_u16(&p, end, &rlen) && (size_t)(end - p) >= rlen;
        if (!ok) break;
        f->rel_path = malloc((size_t)rlen + 1);
        memcpy(f->rel_path, p, rlen);
        f->rel_path[rlen] = '\0';
        p += rlen;
        NSString *relNS = [NSString stringWithUTF8String:f->rel_path];
        NSString *root = f->is_linux ? linuxDir : gameDir;
        NSString *dst = [root stringByAppendingPathComponent:relNS];
        NSString *part = [dst stringByAppendingString:@".p2part"];
        f->dst_path = strdup(dst.fileSystemRepresentation);
        f->part_path = strdup(part.fileSystemRepresentation);
        f->remaining_chunks = f->total_chunks;
    }
    if (ok && cCnt > 0) {
        ok = read_bytes(&p, end, chunks, cCnt * sizeof(P2PlanChunk));
    }
    if (!ok) {
        for (uint32_t i = 0; i < fCnt; ++i) {
            free(files[i].rel_path); free(files[i].dst_path); free(files[i].part_path);
        }
        free(depots); free(files); free(chunks);
        return NO;
    }

    [self freePlanLocked];
    _documentsDir = [docs copy];
    _gameID = [NSString stringWithUTF8String:gid];
    _gameTitle = [NSString stringWithUTF8String:gtitle];
    _cdnHosts = [hosts copy];
    _depots = depots; _depotCount = dCnt;
    _files = files; _fileCount = fCnt;
    _chunks = chunks; _chunkCount = cCnt;
    _grandTotalBytes = gTotal;
    _gameTotalBytes = gmTotal;
    _linuxTotalBytes = lnTotal;
    _initialBytesDone = iDone;
    _initialGameBytesDone = iGame;
    _initialLinuxBytesDone = iLinux;
    _bytesDone = iDone;
    _gameBytesDone = iGame;
    _linuxBytesDone = iLinux;

    _chunkState = calloc(MAX(1u, cCnt), 1);
    _chunkAttempts = calloc(MAX(1u, cCnt), 1);
    _doneBitsLen = (size_t)((cCnt + 7u) / 8u);
    _doneBits = calloc(MAX((size_t)1, _doneBitsLen), 1);

    // Load persisted bitset and reconcile against files on disk
    NSData *bd = [NSData dataWithContentsOfFile:bits_file_path(docs)];
    if (bd.length == _doneBitsLen && _doneBitsLen > 0) {
        memcpy(_doneBits, bd.bytes, _doneBitsLen);
    }
    // Load verified ledger if present
    NSData *vp = [NSData dataWithContentsOfFile:verified_file_path(docs)];
    id vobj = vp.length ? [NSPropertyListSerialization propertyListWithData:vp options:0 format:NULL error:nil] : nil;
    _verifiedCache = [vobj isKindOfClass:[NSDictionary class]] ? [vobj mutableCopy] : [NSMutableDictionary new];

    // Recompute remaining chunks cleanly and finalize any .p2part whose chunks all landed before an app kill
    uint32_t rem = 0;
    for (uint32_t ci = 0; ci < cCnt; ++ci) {
        uint32_t fi = _chunks[ci].file_idx;
        if (fi >= _fileCount) continue;
        BOOL done = bit_is_set(_doneBits, ci);
        if (done) {
            struct stat st;
            BOOL hasDst = (stat(_files[fi].dst_path, &st) == 0 && (uint64_t)st.st_size == _files[fi].file_size);
            BOOL hasPart = (!hasDst && stat(_files[fi].part_path, &st) == 0);
            if (!hasDst && !hasPart) {
                // Backing file vanished; clear bit and re-download cleanly
                _doneBits[ci >> 3] &= (uint8_t)~(1u << (ci & 7u));
                done = NO;
            }
        }
        if (done) {
            _chunkState[ci] = P2_CHUNK_DONE;
            if (_files[fi].remaining_chunks > 0) _files[fi].remaining_chunks--;
            _bytesDone += _chunks[ci].cb_original;
            if (_files[fi].is_linux) _linuxBytesDone += _chunks[ci].cb_original;
            else _gameBytesDone += _chunks[ci].cb_original;
        } else {
            _chunkState[ci] = P2_CHUNK_PENDING;
            rem++;
        }
    }
    // Check any file whose chunks were all marked done: ensure dst_path exists (promote completed .p2part if needed)
    for (uint32_t fi = 0; fi < _fileCount; ++fi) {
        if (_files[fi].remaining_chunks != 0) continue;
        struct stat st;
        if (stat(_files[fi].dst_path, &st) == 0 && (uint64_t)st.st_size == _files[fi].file_size) continue;
        if (stat(_files[fi].part_path, &st) == 0 && (uint64_t)st.st_size == _files[fi].file_size) {
            unlink(_files[fi].dst_path);
            if (rename(_files[fi].part_path, _files[fi].dst_path) == 0) continue;
        }
        // Neither dst nor full-size part exists — reset this file's chunks to PENDING
        _files[fi].remaining_chunks = _files[fi].total_chunks;
        for (uint32_t ci = 0; ci < cCnt; ++ci) {
            if (_chunks[ci].file_idx == fi && _chunkState[ci] == P2_CHUNK_DONE) {
                _chunkState[ci] = P2_CHUNK_PENDING;
                _doneBits[ci >> 3] &= (uint8_t)~(1u << (ci & 7u));
                rem++;
                if (_bytesDone >= _chunks[ci].cb_original) _bytesDone -= _chunks[ci].cb_original;
                if (_files[fi].is_linux) {
                    if (_linuxBytesDone >= _chunks[ci].cb_original) _linuxBytesDone -= _chunks[ci].cb_original;
                } else {
                    if (_gameBytesDone >= _chunks[ci].cb_original) _gameBytesDone -= _chunks[ci].cb_original;
                }
            }
        }
    }
    _chunksRemaining = rem;
    _scanCursor = 0;
    _active = YES;
    _cancelled = NO;
    _finalizing = NO;
    _failed = NO;
    _firstError = nil;
    fprintf(stderr, "[steam-bg] Loaded plan for %s: %u/%u chunks remaining (%.1f/%.1f MB done)\n",
            gid, _chunksRemaining, _chunkCount,
            (double)_bytesDone / 1048576.0, (double)_grandTotalBytes / 1048576.0);
    return YES;
}

// ---- Rolling 3-second throughput estimator & progress emission ----

- (double)recordSpeedLocked:(uint64_t)bytes now:(CFAbsoluteTime)now {
    _speedRing[_speedHead].t = now;
    _speedRing[_speedHead].bytes = bytes;
    _speedHead = (_speedHead + 1) % 128;
    if (_speedCount < 128) _speedCount++;

    CFAbsoluteTime cutoff = now - 3.0;
    uint64_t sum = 0;
    CFAbsoluteTime earliest = now;
    for (int i = 0; i < _speedCount; ++i) {
        int idx = (_speedHead - 1 - i + 128) % 128;
        if (_speedRing[idx].t < cutoff) break;
        sum += _speedRing[idx].bytes;
        if (_speedRing[idx].t < earliest) earliest = _speedRing[idx].t;
    }
    double dt = fmax(0.25, now - earliest);
    return (double)sum / dt;
}

- (void)emitProgressLockedForFileIndex:(uint32_t)fi bps:(double)bps force:(BOOL)force {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && now - _lastProgressEmit < 0.15) return;
    _lastProgressEmit = now;
    void (^cb)(P2SteamDownloadProgress *) = _progressBlock;
    if (!cb) return;

    BOOL isLinux = (fi < _fileCount && _files[fi].is_linux != 0) ||
                   (_gameTotalBytes > 0 && _gameBytesDone >= _gameTotalBytes && _linuxTotalBytes > 0);
    P2SteamDownloadPhase phase = isLinux ? P2SteamDownloadPhaseLinux : P2SteamDownloadPhaseGame;
    uint64_t pTotal = isLinux ? _linuxTotalBytes : _gameTotalBytes;
    uint64_t pDone = MIN(pTotal, isLinux ? _linuxBytesDone : _gameBytesDone);
    uint64_t done = MIN(_grandTotalBytes, _bytesDone);
    NSString *stage = isLinux
        ? @"Downloading Linux runtime..."
        : [NSString stringWithFormat:@"Downloading %@...", _gameTitle ?: @"Left 4 Dead 2"];
    NSString *detail = (fi < _fileCount && _files[fi].rel_path)
        ? [[NSString stringWithUTF8String:_files[fi].rel_path] lastPathComponent]
        : @"Downloading...";

    P2SteamDownloadProgress *p = [P2SteamDownloadProgress new];
    p.phase = phase;
    p.stage = stage;
    p.detail = detail;
    p.fraction = _grandTotalBytes ? fmin(1.0, 0.08 + 0.87 * ((double)done / (double)_grandTotalBytes)) : 0.5;
    p.phaseFraction = pTotal ? fmin(1.0, (double)pDone / (double)pTotal) : 1.0;
    p.bytesDone = done;
    p.bytesTotal = _grandTotalBytes;
    p.phaseBytesDone = pDone;
    p.phaseBytesTotal = pTotal;
    p.bytesPerSecond = bps;
    dispatch_async(dispatch_get_main_queue(), ^{ cb(p); });
}

// ---- Pick next pending chunk ----

- (BOOL)nextPendingChunkLocked:(uint32_t *)outChunkIndex targetState:(uint8_t)state {
    if (_chunkCount == 0 || _chunksRemaining == 0) return NO;
    for (uint32_t pass = 0; pass < 2; ++pass) {
        uint32_t start = (pass == 0) ? _scanCursor : 0;
        uint32_t limit = (pass == 0) ? _chunkCount : _scanCursor;
        for (uint32_t i = start; i < limit; ++i) {
            if (_chunkState[i] == P2_CHUNK_PENDING) {
                _chunkState[i] = state;
                _scanCursor = (i + 1u < _chunkCount) ? (i + 1u) : 0u;
                *outChunkIndex = i;
                return YES;
            }
        }
    }
    return NO;
}

- (NSString *)urlForChunkIndex:(uint32_t)ci attempt:(uint8_t)attempt outHostIndex:(uint32_t *)outHostIdx {
    const P2PlanChunk *ch = &_chunks[ci];
    uint32_t did = _depots[ch->depot_idx].depot_id;
    NSUInteger hcount = _cdnHosts.count;
    // Pin normal attempts (0..3) to top 4 lowest-load SteamCache hosts for HTTP/2 connection reuse;
    // spill over to remaining fallback hosts on retries (attempts 4+).
    NSUInteger primary = MIN((NSUInteger)4, hcount);
    NSUInteger hIdx = (attempt < 4)
        ? ((ci + (NSUInteger)attempt) % primary)
        : ((primary + (NSUInteger)(attempt - 4)) % hcount);
    if (outHostIdx) *outHostIdx = (uint32_t)hIdx;
    return [NSString stringWithFormat:@"https://%@/depot/%u/chunk/%@", _cdnHosts[hIdx], did, hex_sha1(ch->sha)];
}

// ---- Process a downloaded chunk buffer (decrypt + decompress + write + finalize file) ----

- (BOOL)processDownloadedData:(NSData *)rawChunk forChunkIndex:(uint32_t)ci reason:(NSString **)outReason {
    P2PlanChunk ch;
    uint8_t key[32];
    uint32_t fi = 0;
    uint32_t totalChunks = 0;
    uint64_t fileSize = 0;
    uint8_t isLinux = 0;
    char *partPath = NULL;
    char *dstPath = NULL;
    char *relPath = NULL;

    [_lock lock];
    if (!_active || _cancelled || ci >= _chunkCount || _chunkState[ci] == P2_CHUNK_DONE) {
        [_lock unlock];
        return YES;
    }
    ch = _chunks[ci];
    fi = ch.file_idx;
    memcpy(key, _depots[ch.depot_idx].key, 32);
    totalChunks = _files[fi].total_chunks;
    fileSize = _files[fi].file_size;
    isLinux = _files[fi].is_linux;
    partPath = strdup(_files[fi].part_path);
    dstPath = strdup(_files[fi].dst_path);
    relPath = strdup(_files[fi].rel_path);
    [_lock unlock];

    uint8_t *dec = NULL;
    size_t decLen = 0;
    if (p2_steam_symmetric_decrypt(rawChunk.bytes, rawChunk.length, key, &dec, &decLen) != 0) {
        if (outReason) *outReason = [NSString stringWithFormat:@"decrypt failed (%lu B)", (unsigned long)rawChunk.length];
        free(partPath); free(dstPath); free(relPath);
        return NO;
    }
    uint8_t *plain = NULL;
    size_t plainLen = 0;
    int drc = p2_steam_decompress_chunk(dec, decLen, ch.cb_original, &plain, &plainLen);
    free(dec);
    if (drc != 0) {
        if (outReason) *outReason = [NSString stringWithFormat:@"decompress failed (%d)", drc];
        free(partPath); free(dstPath); free(relPath);
        return NO;
    }

    BOOL writeOk = NO;
    if (totalChunks == 1 && ch.offset == 0) {
        // Fast single-chunk path: write temp + rename without touching the multi-chunk LRU FD cache!
        [self ensureParentDirForPath:dstPath];
        int fd = open(partPath, O_CREAT | O_WRONLY | O_TRUNC, 0644);
        if (fd >= 0) {
            ssize_t wr = (plainLen == 0) ? 0 : write(fd, plain, plainLen);
            close(fd);
            if (wr == (ssize_t)plainLen) {
                unlink(dstPath);
                writeOk = (rename(partPath, dstPath) == 0);
            }
        }
    } else {
        int fd = [self acquireFdForFileIndex:fi partPath:partPath fileSize:fileSize];
        if (fd >= 0) {
            ssize_t wr = (plainLen == 0) ? 0 : pwrite(fd, plain, plainLen, (off_t)ch.offset);
            [self releaseFd:fd forFileIndex:fi];
            writeOk = (wr == (ssize_t)plainLen);
        }
    }
    free(plain);
    if (!writeOk) {
        if (outReason) *outReason = @"disk write failed";
        free(partPath); free(dstPath); free(relPath);
        return NO;
    }

    // Mark chunk DONE (idempotent) and finalize multi-chunk file if its last chunk just landed
    BOOL fileCompleted = NO;
    BOOL allDoneNow = NO;
    [_lock lock];
    if (_active && !_cancelled && ci < _chunkCount && _chunkState[ci] != P2_CHUNK_DONE) {
        _chunkState[ci] = P2_CHUNK_DONE;
        bit_set(_doneBits, ci);
        if (_chunksRemaining > 0) _chunksRemaining--;
        _bytesDone += plainLen;
        if (_files[fi].is_linux) _linuxBytesDone += plainLen;
        else _gameBytesDone += plainLen;
        if (_files[fi].remaining_chunks > 0) {
            _files[fi].remaining_chunks--;
            if (_files[fi].remaining_chunks == 0) fileCompleted = YES;
        }
        _dirtyDoneCount++;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        double bps = [self recordSpeedLocked:plainLen now:now];
        if (_dirtyDoneCount >= 40 || (now - _lastBitsSave > 2.5)) {
            [self saveBitsetLocked];
        }
        [self emitProgressLockedForFileIndex:fi bps:bps force:(fileCompleted && _chunksRemaining == 0)];
        if (_chunksRemaining == 0 && !_finalizing) {
            _finalizing = YES;
            allDoneNow = YES;
        }
    }
    [_lock unlock];

    if (fileCompleted) {
        if (totalChunks > 1) {
            [self closeFdForFileIndex:fi];
            unlink(dstPath);
            (void)rename(partPath, dstPath);
        }
        struct stat st;
        if (stat(dstPath, &st) == 0 && relPath) {
            NSString *keyRel = [NSString stringWithFormat:@"%d:%s", (int)isLinux, relPath];
            [_lock lock];
            if (_verifiedCache) {
                _verifiedCache[keyRel] = @[@((uint64_t)st.st_size), @((long long)st.st_mtime)];
            }
            [_lock unlock];
        }
    }

    free(partPath); free(dstPath); free(relPath);
    if (allDoneNow) {
        [self finalizeDownloadAndPrep];
    }
    return YES;
}

- (void)handleChunkFailureForIndex:(uint32_t)ci fromBackground:(BOOL)fromBG reason:(NSString *)reason {
    BOOL shouldFail = NO;
    NSError *errToDeliver = nil;
    [_lock lock];
    if (!_active || _cancelled || ci >= _chunkCount || _chunkState[ci] == P2_CHUNK_DONE) {
        [_lock unlock];
        return;
    }
    // If transitioning to background caused a foreground socket drop, reset cleanly to PENDING without burning attempts!
    BOOL inBg = atomic_load(&g_app_in_background) != 0;
    if (!fromBG && inBg) {
        _chunkState[ci] = P2_CHUNK_PENDING;
        [_lock unlock];
        return;
    }
    _chunkAttempts[ci]++;
    if (_chunkAttempts[ci] < P2_MAX_CHUNK_ATTEMPTS || inBg) {
        // Keep retrying across CDN hosts (in background, wrap attempt modulo host count so transient Wi-Fi blips recover)
        if (_chunkAttempts[ci] >= 200) _chunkAttempts[ci] = 4;
        _chunkState[ci] = P2_CHUNK_PENDING;
        if (ci < _scanCursor) _scanCursor = ci;
    } else {
        _chunkState[ci] = P2_CHUNK_PENDING;
        if (!_failed) {
            _failed = YES;
            uint32_t fi = _chunks[ci].file_idx;
            NSString *fname = (fi < _fileCount && _files[fi].rel_path)
                ? [[NSString stringWithUTF8String:_files[fi].rel_path] lastPathComponent]
                : @"chunk";
            _firstError = steam_error(-38, [NSString stringWithFormat:@"Failed downloading %@ (%@). Tap Retry to resume.", fname, reason ?: @"network"]);
            errToDeliver = _firstError;
            shouldFail = YES;
            [self saveBitsetLocked];
        }
    }
    [_lock unlock];

    if (shouldFail) {
        fprintf(stderr, "[steam] fatal chunk failure: %s\n", errToDeliver.localizedDescription.UTF8String);
        [self failActiveDownloadWithError:errToDeliver];
    }
}

// ---- Foreground 48-way HTTP/2 Pump ----

- (void)pumpForegroundTasks {
    if (atomic_load(&g_app_in_background)) return;
    for (;;) {
        uint32_t ci = 0;
        uint8_t attempt = 0;
        NSString *urlStr = nil;

        [_lock lock];
        if (!_active || _cancelled || _failed || _finalizing || atomic_load(&g_app_in_background)) {
            [_lock unlock];
            return;
        }
        if (_fgInFlight >= P2_FG_WINDOW) {
            [_lock unlock];
            return;
        }
        if (![self nextPendingChunkLocked:&ci targetState:P2_CHUNK_IN_FG]) {
            [_lock unlock];
            return;
        }
        attempt = _chunkAttempts[ci];
        urlStr = [self urlForChunkIndex:ci attempt:attempt outHostIndex:NULL];
        _fgInFlight++;
        [_lock unlock];

        NSURL *url = [NSURL URLWithString:urlStr];
        __weak typeof(self) weakSelf = self;
        NSURLSessionDataTask *task = [_fgSession dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            NSInteger code = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            if (e || code != 200 || !d.length) {
                NSString *reason = code ? [NSString stringWithFormat:@"HTTP %ld", (long)code]
                                        : (e.localizedDescription ?: @"network error");
                [s handleChunkFailureForIndex:ci fromBackground:NO reason:reason];
                [s->_lock lock];
                if (s->_fgInFlight > 0) s->_fgInFlight--;
                [s->_lock unlock];
                if (!atomic_load(&g_app_in_background)) [s pumpForegroundTasks];
                return;
            }
            dispatch_group_enter(s->_ioGroup);
            dispatch_async(s->_cpuQueue, ^{
                dispatch_semaphore_wait(s->_cpuSemFg, DISPATCH_TIME_FOREVER);
                NSString *procReason = nil;
                BOOL ok = [s processDownloadedData:d forChunkIndex:ci reason:&procReason];
                dispatch_semaphore_signal(s->_cpuSemFg);
                if (!ok) {
                    [s handleChunkFailureForIndex:ci fromBackground:NO reason:procReason ?: @"decode"];
                }
                [s->_lock lock];
                if (s->_fgInFlight > 0) s->_fgInFlight--;
                [s->_lock unlock];
                dispatch_group_leave(s->_ioGroup);
                if (!atomic_load(&g_app_in_background)) [s pumpForegroundTasks];
            });
        }];
        [task resume];
    }
}

// ---- Background Out-of-Process nsurlsessiond Pump (200-chunk sliding window!) ----

- (void)pumpBackgroundTasks {
    [self ensureBackgroundSession];
    int queuedNow = 0;
    for (;;) {
        uint32_t ci = 0;
        uint32_t hostIdx = 0;
        uint8_t attempt = 0;
        NSString *urlStr = nil;

        [_lock lock];
        if (!_active || _cancelled || _failed || _finalizing || _reconcilingBgTasks) {
            [_lock unlock];
            break;
        }
        if (_bgInFlight >= P2_BG_WINDOW) {
            [_lock unlock];
            break;
        }
        if (![self nextPendingChunkLocked:&ci targetState:P2_CHUNK_IN_BG]) {
            [_lock unlock];
            break;
        }
        attempt = _chunkAttempts[ci];
        urlStr = [self urlForChunkIndex:ci attempt:attempt outHostIndex:&hostIdx];
        _bgInFlight++;
        [_lock unlock];

        NSURLSessionDownloadTask *task = [_bgSession downloadTaskWithURL:[NSURL URLWithString:urlStr]];
        task.taskDescription = [NSString stringWithFormat:@"%u:%u:%u", ci, hostIdx, (unsigned)attempt];
        [task resume];
        queuedNow++;
    }
    if (queuedNow > 0) {
        fprintf(stderr, "[steam-bg] Enqueued %d background tasks in nsurlsessiond (in-flight=%u, remaining=%u)\n",
                queuedNow, _bgInFlight, _chunksRemaining);
    }
}

// ---- NSURLSessionDownloadDelegate ----

static BOOL parse_task_desc(NSString *desc, uint32_t *outCI, uint32_t *outHost, uint32_t *outAttempt) {
    if (!desc.length) return NO;
    unsigned ci = 0, h = 0, a = 0;
    if (sscanf(desc.UTF8String, "%u:%u:%u", &ci, &h, &a) != 3) return NO;
    if (outCI) *outCI = ci;
    if (outHost) *outHost = h;
    if (outAttempt) *outAttempt = a;
    return YES;
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    (void)session;
    uint32_t ci = 0;
    if (!parse_task_desc(downloadTask.taskDescription, &ci, NULL, NULL)) return;

    NSInteger code = [downloadTask.response isKindOfClass:[NSHTTPURLResponse class]]
        ? ((NSHTTPURLResponse *)downloadTask.response).statusCode : 0;

    // Decode & pwrite synchronously on _bgDelegateQueue inside @autoreleasepool gated by _cpuSemBg.
    // This caps peak background wakeup memory at ~2-4 MB (avoiding iOS Jetsam kills when nsurlsessiond
    // delivers 200 completed chunks in a burst) while keeping file access before iOS deletes `location`.
    dispatch_group_enter(_ioGroup);
    @autoreleasepool {
        NSData *raw = (code == 200)
            ? [NSData dataWithContentsOfURL:location options:NSDataReadingMappedIfSafe error:nil]
            : nil;
        if (!raw.length) {
            NSString *reason = code ? [NSString stringWithFormat:@"HTTP %ld", (long)code] : @"empty response";
            [self handleChunkFailureForIndex:ci fromBackground:YES reason:reason];
        } else {
            dispatch_semaphore_t sem = atomic_load(&g_app_in_background) ? _cpuSemBg : _cpuSemFg;
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            NSString *reason = nil;
            BOOL ok = [self processDownloadedData:raw forChunkIndex:ci reason:&reason];
            dispatch_semaphore_signal(sem);
            if (!ok) {
                [self handleChunkFailureForIndex:ci fromBackground:YES reason:reason ?: @"decode"];
            }
        }
    }
    dispatch_group_leave(_ioGroup);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(nullable NSError *)error {
    (void)session;
    uint32_t ci = 0;
    BOOL valid = parse_task_desc(task.taskDescription, &ci, NULL, NULL);

    [_lock lock];
    if (_bgInFlight > 0) _bgInFlight--;
    [_lock unlock];

    if (valid && error) {
        if (error.code == NSURLErrorCancelled) {
            // Intentional foreground handoff or user cancel; return to pending if not done
            [_lock lock];
            if (_active && !_cancelled && ci < _chunkCount && _chunkState[ci] == P2_CHUNK_IN_BG) {
                _chunkState[ci] = P2_CHUNK_PENDING;
                if (ci < _scanCursor) _scanCursor = ci;
            }
            [_lock unlock];
            return;
        }
        [self handleChunkFailureForIndex:ci fromBackground:YES reason:error.localizedDescription ?: @"network"];
    }
    if (atomic_load(&g_app_in_background)) {
        [self pumpBackgroundTasks];
    }
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    (void)session;
    fprintf(stderr, "[steam-bg] URLSessionDidFinishEventsForBackgroundURLSession — waiting for decrypt/IO group\n");
    dispatch_group_notify(_ioGroup, dispatch_get_main_queue(), ^{
        [self->_lock lock];
        if (self->_active) {
            [self saveBitsetLocked];
        }
        BOOL stillNeedBG = self->_active && !self->_cancelled && !self->_failed && !self->_finalizing && self->_chunksRemaining > 0;
        [self->_lock unlock];

        if (stillNeedBG) {
            [self pumpBackgroundTasks];
        }
        [self saveVerifiedCache];

        void (^handler)(void) = nil;
        [self->_lock lock];
        handler = self->_bgSessionCompletionHandler;
        self->_bgSessionCompletionHandler = nil;
        [self->_lock unlock];
        fprintf(stderr, "[steam-bg] Calling iOS background URLSession completionHandler (remaining=%u)\n", self->_chunksRemaining);
        if (handler) handler();
    });
}

// ---- Lifecycle Transitions (Foreground <-> Background) ----

- (void)appDidEnterBackground {
    atomic_store(&g_app_in_background, 1);
    [self setIdleTimerDisabled:NO];

    [_lock lock];
    _inBackgroundMode = YES;
    BOOL active = _active && !_cancelled && !_failed && !_finalizing;
    if (active) {
        [self saveBitsetLocked];
    }
    [_lock unlock];
    if (!active) return;

    fprintf(stderr, "[steam-bg] App entered background — handing off to nsurlsessiond background downloads!\n");
    [self saveVerifiedCache];

    // Grab ~25-30s background task bridge while queuing 180 out-of-process nsurlsessiond tasks
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_bgTaskID != UIBackgroundTaskInvalid) {
            [UIApplication.sharedApplication endBackgroundTask:self->_bgTaskID];
            self->_bgTaskID = UIBackgroundTaskInvalid;
        }
        __weak typeof(self) weakSelf = self;
        self->_bgTaskID = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"L4D2SteamBackgroundDownload"
                                                                   expirationHandler:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            [s->_lock lock];
            if (s->_active) [s saveBitsetLocked];
            [s->_lock unlock];
            [s saveVerifiedCache];
            [s pumpBackgroundTasks];
            if (s->_bgTaskID != UIBackgroundTaskInvalid) {
                UIBackgroundTaskIdentifier tid = s->_bgTaskID;
                s->_bgTaskID = UIBackgroundTaskInvalid;
                [UIApplication.sharedApplication endBackgroundTask:tid];
            }
            fprintf(stderr, "[steam-bg] Background task bridge ended cleanly; nsurlsessiond continues downloading.\n");
        }];
    });

    [self pumpBackgroundTasks];
}

- (void)appWillEnterForeground {
    atomic_store(&g_app_in_background, 0);
    [self switchBackToForeground];
}

- (void)appDidBecomeActive {
    atomic_store(&g_app_in_background, 0);
    [self switchBackToForeground];
}

- (void)switchBackToForeground {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_bgTaskID != UIBackgroundTaskInvalid) {
            UIBackgroundTaskIdentifier tid = self->_bgTaskID;
            self->_bgTaskID = UIBackgroundTaskInvalid;
            [UIApplication.sharedApplication endBackgroundTask:tid];
        }
    });

    [_lock lock];
    BOOL active = _active && !_cancelled && !_failed && !_finalizing;
    BOOL wasBg = _inBackgroundMode || _bgInFlight > 0;
    _inBackgroundMode = NO;
    [_lock unlock];
    if (!active) return;

    [self setIdleTimerDisabled:YES];
    if (!wasBg) {
        [self pumpForegroundTasks];
        return;
    }
    fprintf(stderr, "[steam-bg] Returned to foreground — switching back to %d-way HTTP/2 fast pump!\n", P2_FG_WINDOW);

    // Cancel unstarted/in-flight nsurlsessiond tasks so fast foreground HTTP/2 takes over immediately
    // (every already-downloaded chunk stays marked DONE in the bitset!).
    [_bgSession getTasksWithCompletionHandler:^(NSArray *dataTasks, NSArray *uploadTasks, NSArray<NSURLSessionDownloadTask *> *downloadTasks) {
        (void)dataTasks; (void)uploadTasks;
        for (NSURLSessionDownloadTask *t in downloadTasks) {
            [t cancel];
        }
        [self->_lock lock];
        for (uint32_t i = 0; i < self->_chunkCount; ++i) {
            if (self->_chunkState[i] == P2_CHUNK_IN_BG) {
                self->_chunkState[i] = P2_CHUNK_PENDING;
            }
        }
        self->_bgInFlight = 0;
        self->_scanCursor = 0;
        [self emitProgressLockedForFileIndex:0 bps:0 force:YES];
        [self->_lock unlock];
        [self pumpForegroundTasks];
    }];
}

- (void)handleBackgroundSessionIdentifier:(NSString *)identifier
                        completionHandler:(void (^)(void))completionHandler {
    fprintf(stderr, "[steam-bg] handleEventsForBackgroundURLSession: %s\n", identifier.UTF8String);
    [self ensureBackgroundSession];
    [_lock lock];
    _bgSessionCompletionHandler = [completionHandler copy];
    _inBackgroundMode = YES;
    BOOL needLoad = !_active;
    [_lock unlock];

    if (needLoad) {
        NSString *docs = default_documents_dir();
        [_lock lock];
        BOOL loaded = [self loadPlanLockedFromDocuments:docs];
        BOOL immediateDone = loaded && (_chunksRemaining == 0);
        if (immediateDone) _finalizing = YES;
        else if (loaded) _reconcilingBgTasks = YES;
        [_lock unlock];
        if (immediateDone) {
            [self finalizeDownloadAndPrep];
        } else if (loaded) {
            fprintf(stderr, "[steam-bg] Reattached persisted plan on background launch — reconciling live nsurlsessiond tasks\n");
            dispatch_group_enter(_ioGroup);
            [_bgSession getTasksWithCompletionHandler:^(NSArray *d, NSArray *u, NSArray<NSURLSessionDownloadTask *> *dl) {
                (void)d; (void)u;
                [self->_lock lock];
                uint32_t liveCount = 0;
                for (NSURLSessionDownloadTask *t in dl) {
                    if (t.state == NSURLSessionTaskStateRunning || t.state == NSURLSessionTaskStateSuspended) {
                        uint32_t ci = 0;
                        if (parse_task_desc(t.taskDescription, &ci, NULL, NULL) &&
                            ci < self->_chunkCount && self->_chunkState[ci] == P2_CHUNK_PENDING) {
                            self->_chunkState[ci] = P2_CHUNK_IN_BG;
                            liveCount++;
                        }
                    }
                }
                self->_bgInFlight = liveCount;
                self->_reconcilingBgTasks = NO;
                [self->_lock unlock];
                if (atomic_load(&g_app_in_background)) {
                    [self pumpBackgroundTasks];
                }
                dispatch_group_leave(self->_ioGroup);
            }];
        }
    }
}

// ---- Start / Resume / Finalize / Cancel ----

- (void)startWithDocuments:(NSString *)docs
                    gameID:(NSString *)gameID
                 gameTitle:(NSString *)gameTitle
                  cdnHosts:(NSArray<NSString *> *)cdnHosts
                    depots:(const P2PlanDepot *)depots
                depotCount:(uint32_t)depotCount
                     files:(P2PlanFile *)files
                 fileCount:(uint32_t)fileCount
                    chunks:(P2PlanChunk *)chunks
                chunkCount:(uint32_t)chunkCount
           grandTotalBytes:(uint64_t)grandTotal
            gameTotalBytes:(uint64_t)gameTotal
           linuxTotalBytes:(uint64_t)linuxTotal
          initialBytesDone:(uint64_t)initDone
      initialGameBytesDone:(uint64_t)initGameDone
     initialLinuxBytesDone:(uint64_t)initLinuxDone
                  progress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
                completion:(void (^_Nullable)(NSError *_Nullable))completionBlock {
    [self requestNotificationPermission];
    [_lock lock];
    [self freePlanLocked];

    _documentsDir = [docs copy];
    _gameID = [gameID copy];
    _gameTitle = [gameTitle copy];
    _cdnHosts = [cdnHosts copy];
    _depots = calloc(MAX(1u, depotCount), sizeof(P2PlanDepot));
    if (depotCount) memcpy(_depots, depots, depotCount * sizeof(P2PlanDepot));
    _depotCount = depotCount;
    _files = files;
    _fileCount = fileCount;
    _chunks = chunks;
    _chunkCount = chunkCount;
    _grandTotalBytes = grandTotal;
    _gameTotalBytes = gameTotal;
    _linuxTotalBytes = linuxTotal;
    _initialBytesDone = initDone;
    _initialGameBytesDone = initGameDone;
    _initialLinuxBytesDone = initLinuxDone;
    _bytesDone = initDone;
    _gameBytesDone = initGameDone;
    _linuxBytesDone = initLinuxDone;

    _chunkState = calloc(MAX(1u, chunkCount), 1);
    _chunkAttempts = calloc(MAX(1u, chunkCount), 1);
    _doneBitsLen = (size_t)((chunkCount + 7u) / 8u);
    _doneBits = calloc(MAX((size_t)1, _doneBitsLen), 1);
    _chunksRemaining = chunkCount;
    _scanCursor = 0;
    _active = YES;
    _cancelled = NO;
    _finalizing = NO;
    _failed = NO;
    _firstError = nil;
    _progressBlock = [progressBlock copy];
    _completionBlock = [completionBlock copy];

    // Load verified ledger if present
    NSData *vp = [NSData dataWithContentsOfFile:verified_file_path(docs)];
    id vobj = vp.length ? [NSPropertyListSerialization propertyListWithData:vp options:0 format:NULL error:nil] : nil;
    _verifiedCache = [vobj isKindOfClass:[NSDictionary class]] ? [vobj mutableCopy] : [NSMutableDictionary new];

    [self savePlanLocked];
    BOOL immediateDone = (_chunksRemaining == 0);
    if (immediateDone) _finalizing = YES;
    [_lock unlock];

    if (immediateDone) {
        [self finalizeDownloadAndPrep];
        return;
    }

    if (atomic_load(&g_app_in_background)) {
        [self pumpBackgroundTasks];
    } else {
        [self setIdleTimerDisabled:YES];
        [self pumpForegroundTasks];
    }
}

- (BOOL)resumeFromDocuments:(NSString *)docs
                   progress:(void (^_Nullable)(P2SteamDownloadProgress *))progressBlock
                 completion:(void (^_Nullable)(NSError *_Nullable))completionBlock {
    [_lock lock];
    if (_active && !_cancelled && !_failed) {
        if (progressBlock) _progressBlock = [progressBlock copy];
        if (completionBlock) _completionBlock = [completionBlock copy];
        [self emitProgressLockedForFileIndex:0 bps:0 force:YES];
        [_lock unlock];
        if (!atomic_load(&g_app_in_background)) {
            [self setIdleTimerDisabled:YES];
            [self pumpForegroundTasks];
        }
        return YES;
    }
    BOOL loaded = [self loadPlanLockedFromDocuments:docs];
    if (!loaded) {
        [_lock unlock];
        return NO;
    }
    if (progressBlock) _progressBlock = [progressBlock copy];
    if (completionBlock) _completionBlock = [completionBlock copy];
    BOOL immediateDone = (_chunksRemaining == 0);
    if (immediateDone) _finalizing = YES;
    [self emitProgressLockedForFileIndex:0 bps:0 force:YES];
    [_lock unlock];

    if (immediateDone) {
        [self finalizeDownloadAndPrep];
        return YES;
    }
    [self requestNotificationPermission];
    if (atomic_load(&g_app_in_background)) {
        [_lock lock];
        _inBackgroundMode = YES;
        [_lock unlock];
        [self pumpBackgroundTasks];
    } else {
        [_lock lock];
        _inBackgroundMode = YES; // Force reconciliation/cancel of any leftover nsurlsessiond tasks
        [_lock unlock];
        [self setIdleTimerDisabled:YES];
        [self switchBackToForeground];
    }
    return YES;
}

- (void)finalizeDownloadAndPrep {
    dispatch_group_enter(_ioGroup);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self closeAllFds];
        [self saveVerifiedCache];

        NSString *docs = nil, *gid = nil, *title = nil;
        uint64_t grand = 0, linuxTot = 0;
        void (^prog)(P2SteamDownloadProgress *) = nil;
        void (^comp)(NSError *_Nullable) = nil;

        [self->_lock lock];
        docs = [self->_documentsDir copy];
        gid = [self->_gameID copy];
        title = [self->_gameTitle copy];
        grand = self->_grandTotalBytes;
        linuxTot = self->_linuxTotalBytes;
        prog = self->_progressBlock;
        comp = self->_completionBlock;
        [self->_lock unlock];

        NSString *gameDir = [docs stringByAppendingPathComponent:@"game"];
        NSString *linuxDir = [docs stringByAppendingPathComponent:@"linux"];
        NSString *prepDir = [docs stringByAppendingPathComponent:@"prep"];

        if (prog) {
            P2SteamDownloadProgress *p = [P2SteamDownloadProgress new];
            p.phase = P2SteamDownloadPhasePrep;
            p.stage = @"Preparing Linux runtime...";
            p.detail = @"Relocating Linux modules on device";
            p.fraction = 0.96;
            p.phaseFraction = 0.95;
            p.bytesDone = grand; p.bytesTotal = grand;
            p.phaseBytesDone = linuxTot; p.phaseBytesTotal = linuxTot;
            dispatch_async(dispatch_get_main_queue(), ^{ prog(p); });
        }

        char prepErr[512] = "";
        int prc = p2_elfprep_prepare(gid.UTF8String ?: "l4d2",
                                     linuxDir.fileSystemRepresentation,
                                     prepDir.fileSystemRepresentation,
                                     NULL, NULL, prepErr, sizeof(prepErr));

        for (NSString *dir in @[gameDir, linuxDir, prepDir]) {
            NSURL *u = [NSURL fileURLWithPath:dir isDirectory:YES];
            [u setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
        }

        [self removePlanFilesForDocuments:docs];
        [self->_lock lock];
        self->_active = NO;
        self->_finalizing = NO;
        self->_inBackgroundMode = NO;
        [self freePlanLocked];
        self->_progressBlock = nil;
        self->_completionBlock = nil;
        [self->_lock unlock];
        [self setIdleTimerDisabled:NO];

        if (prc != 0) {
            NSString *msg = prepErr[0] ? [NSString stringWithUTF8String:prepErr] : @"Failed to prepare Linux modules.";
            NSError *err = steam_error(-40, msg);
            if (comp) dispatch_async(dispatch_get_main_queue(), ^{ comp(err); });
            dispatch_group_leave(self->_ioGroup);
            return;
        }

        if (prog) {
            P2SteamDownloadProgress *p = [P2SteamDownloadProgress new];
            p.phase = P2SteamDownloadPhasePrep;
            p.stage = @"Ready to play!";
            p.detail = [NSString stringWithFormat:@"%@ installed and verified", title ?: @"Left 4 Dead 2"];
            p.fraction = 1.0; p.phaseFraction = 1.0;
            p.bytesDone = grand; p.bytesTotal = grand;
            p.phaseBytesDone = linuxTot; p.phaseBytesTotal = linuxTot;
            dispatch_async(dispatch_get_main_queue(), ^{ prog(p); });
        }
        if (atomic_load(&g_app_in_background)) {
            [self postReadyNotificationForTitle:title];
        }
        if (comp) dispatch_async(dispatch_get_main_queue(), ^{ comp(nil); });
        dispatch_group_leave(self->_ioGroup);
    });
}

- (void)failActiveDownloadWithError:(NSError *)err {
    [_lock lock];
    void (^comp)(NSError *_Nullable) = _completionBlock;
    _active = NO;
    _completionBlock = nil;
    _progressBlock = nil;
    // Keep plan + bitset on disk so tapping Retry resumes at the exact chunk!
    [self saveBitsetLocked];
    [self freePlanLocked];
    [_lock unlock];
    [self saveVerifiedCache];
    [self setIdleTimerDisabled:NO];
    [_fgSession invalidateAndCancel];
    [self recreateForegroundSession];
    [_bgSession getTasksWithCompletionHandler:^(NSArray *d, NSArray *u, NSArray<NSURLSessionDownloadTask *> *dl) {
        (void)d; (void)u;
        for (NSURLSessionDownloadTask *t in dl) [t cancel];
    }];
    if (comp) dispatch_async(dispatch_get_main_queue(), ^{ comp(err); });
}

- (void)cancelAndClearPlan:(BOOL)clearPlan {
    [_lock lock];
    BOOL wasActive = _active;
    NSString *docs = _documentsDir.length ? [_documentsDir copy] : default_documents_dir();
    void (^comp)(NSError *_Nullable) = _completionBlock;
    _cancelled = YES;
    _active = NO;
    _inBackgroundMode = NO;
    _reconcilingBgTasks = NO;
    _completionBlock = nil;
    _progressBlock = nil;
    if (!clearPlan && wasActive) [self saveBitsetLocked];
    [self freePlanLocked];
    [_lock unlock];

    if (clearPlan && docs.length) {
        [self removePlanFilesForDocuments:docs];
    }
    [self saveVerifiedCache];
    [self setIdleTimerDisabled:NO];
    [_fgSession invalidateAndCancel];
    [self recreateForegroundSession];
    [_bgSession getTasksWithCompletionHandler:^(NSArray *d, NSArray *u, NSArray<NSURLSessionDownloadTask *> *dl) {
        (void)d; (void)u;
        for (NSURLSessionDownloadTask *t in dl) [t cancel];
    }];
    if (wasActive && comp) {
        dispatch_async(dispatch_get_main_queue(), ^{ comp(steam_error(-999, @"Download cancelled.")); });
    }
}

@end

// Hook application:handleEventsForBackgroundURLSession:completionHandler: onto SDLUIKitDelegate
// so iOS wakes our process cleanly when nsurlsessiond finishes a background download batch.
static void p2_handle_bg_url_session(id self, SEL _cmd, UIApplication *app, NSString *identifier, void (^completionHandler)(void)) {
    (void)self; (void)_cmd; (void)app;
    if ([identifier isEqualToString:bg_session_identifier()]) {
        [P2SteamDownloadEngine.shared handleBackgroundSessionIdentifier:identifier completionHandler:completionHandler];
    } else if (completionHandler) {
        completionHandler();
    }
}

__attribute__((constructor)) static void install_bg_url_session_delegate_hook(void) {
    Class delCls = NSClassFromString(@"SDLUIKitDelegate");
    if (!delCls) return;
    SEL sel = @selector(application:handleEventsForBackgroundURLSession:completionHandler:);
    if (!class_getInstanceMethod(delCls, sel)) {
        class_addMethod(delCls, sel, (IMP)p2_handle_bg_url_session, "v@:@@?");
    } else {
        method_setImplementation(class_getInstanceMethod(delCls, sel), (IMP)p2_handle_bg_url_session);
    }
}

void p2_steam_wait_if_background_launch(void) {
    if (![NSThread isMainThread]) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) return;
    atomic_store(&g_app_in_background, 1);
    fprintf(stderr, "[steam-bg] Launched in background — pumping runloop for nsurlsessiond events.\n");
    // Ensure singleton background session is instantiated so iOS delivers queued download events immediately
    [P2SteamDownloadEngine.shared isActive];
    while (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, true);
    }
    atomic_store(&g_app_in_background, 0);
}

@interface P2SteamClient () {
    _Atomic int _cancelled;
    _Atomic uint64_t _authGeneration;
    uint64_t _clientID;
    uint64_t _steamID;
    int32_t _sessionID;
    int32_t _guardCodeType;
    uint64_t _nextJobID;
}
@property (nonatomic, copy) NSString *accountName;
@property (nonatomic, copy) NSData *requestID;
@property (nonatomic, copy) NSString *refreshToken;
@property (nonatomic, strong) NSURLSession *httpSession;
@property (nonatomic, strong) NSURLSession *cdnSession;
@property (nonatomic, strong, nullable) NSURLSessionWebSocketTask *wsTask;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) dispatch_queue_t cmLock;
@property (nonatomic, strong) dispatch_semaphore_t pollWakeSem;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, void (^)(NSData *body, int32_t eresult)> *jobWaiters;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, void (^)(P2SteamPacket pkt)> *emsgWaiters;
@property (nonatomic, strong, nullable) dispatch_source_t heartbeatTimer;
@end

@implementation P2SteamClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _workQueue = dispatch_queue_create("com.portal2.steam.work", DISPATCH_QUEUE_SERIAL);
        _cmLock = dispatch_queue_create("com.portal2.steam.cmlock", DISPATCH_QUEUE_SERIAL);
        _pollWakeSem = dispatch_semaphore_create(0);
        _jobWaiters = [NSMutableDictionary new];
        _emsgWaiters = [NSMutableDictionary new];
        _nextJobID = 1000;

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 30;
        cfg.timeoutIntervalForResource = 120;
        _httpSession = [NSURLSession sessionWithConfiguration:cfg];

        NSURLSessionConfiguration *cdnCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cdnCfg.HTTPMaximumConnectionsPerHost = 8;
        cdnCfg.timeoutIntervalForRequest = 30;
        cdnCfg.timeoutIntervalForResource = 180;
        _cdnSession = [NSURLSession sessionWithConfiguration:cdnCfg];
    }
    return self;
}

- (void)dealloc {
    [self detachUI];
}

- (BOOL)isAuthenticated {
    return self.refreshToken.length > 0;
}

- (void)wakeAuthPoll {
    dispatch_semaphore_signal(self.pollWakeSem);
}

- (void)signOut {
    [self cancel];
    self.refreshToken = nil;
    self.accountName = nil;
    self->_steamID = 0;
    self->_clientID = 0;
    self.requestID = nil;
}

- (void)detachUI {
    atomic_store(&_cancelled, 1);
    atomic_fetch_add(&_authGeneration, 1);
    dispatch_semaphore_signal(self.pollWakeSem);
    [P2SteamDownloadEngine.shared detachCallbacks];
    dispatch_async(self.cmLock, ^{
        if (self.heartbeatTimer) {
            dispatch_source_cancel(self.heartbeatTimer);
            self.heartbeatTimer = nil;
        }
        [self.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil];
        self.wsTask = nil;
        [self.jobWaiters removeAllObjects];
        [self.emsgWaiters removeAllObjects];
    });
}

- (void)cancel {
    [self detachUI];
    [P2SteamDownloadEngine.shared cancelAndClearPlan:YES];
    [self.cdnSession invalidateAndCancel];
    NSURLSessionConfiguration *cdnCfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cdnCfg.HTTPMaximumConnectionsPerHost = 16;
    cdnCfg.timeoutIntervalForRequest = 30;
    cdnCfg.timeoutIntervalForResource = 180;
    self.cdnSession = [NSURLSession sessionWithConfiguration:cdnCfg];
}

- (BOOL)hasPendingBackgroundDownloadInDocuments:(NSString *)documentsPath {
    return [P2SteamDownloadEngine.shared isActive] ||
           [P2SteamDownloadEngine.shared hasPendingPlanInDocuments:documentsPath];
}

- (void)resumePendingBackgroundDownloadInDocuments:(NSString *)documentsPath
                                          progress:(void (^)(P2SteamDownloadProgress *))progressBlock
                                        completion:(void (^)(NSError *_Nullable))completion {
    if (![P2SteamDownloadEngine.shared resumeFromDocuments:documentsPath progress:progressBlock completion:completion]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(steam_error(-41, @"No active download found to resume."));
        });
    }
}

// ---- Synchronous HTTP helper on workQueue ----

- (nullable NSDictionary *)httpJSONRequest:(NSURLRequest *)req
                                  eresult:(int32_t *_Nullable)outEResult
                                    error:(NSError **)outError {
    if (atomic_load(&_cancelled)) {
        if (outError) *outError = steam_error(-999, @"Cancelled.");
        return nil;
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block NSHTTPURLResponse *httpResp = nil;
    __block NSError *netErr = nil;

    NSURLSessionDataTask *task = [self.httpSession dataTaskWithRequest:req
                                                     completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        respData = d;
        httpResp = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil;
        netErr = e;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);

    if (atomic_load(&_cancelled)) {
        if (outError) *outError = steam_error(-999, @"Cancelled.");
        return nil;
    }
    if (netErr) {
        if (outError) *outError = netErr;
        return nil;
    }
    int32_t er = 1;
    NSString *erHeader = httpResp.allHeaderFields[@"x-eresult"] ?: httpResp.allHeaderFields[@"X-eresult"];
    if (erHeader.length) er = (int32_t)erHeader.integerValue;
    if (outEResult) *outEResult = er;

    if (!respData.length) {
        if (outError) *outError = steam_error(er != 1 ? er : -1, er != 1 ? eresult_message(er) : @"Empty response from Steam.");
        return nil;
    }
    NSError *jsonErr = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:&jsonErr];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        if (outError) *outError = jsonErr ?: steam_error(-2, @"Unexpected response from Steam.");
        return nil;
    }
    return (NSDictionary *)obj;
}

- (nullable NSDictionary *)postSteamAuthMethod:(NSString *)method
                                      protobuf:(const P2PbBuf *)pb
                                       eresult:(int32_t *_Nullable)outEResult
                                         error:(NSError **)outError {
    NSData *pbData = [NSData dataWithBytes:pb->data length:pb->len];
    NSString *b64 = [pbData base64EncodedStringWithOptions:0];
    NSString *urlStr = [NSString stringWithFormat:@"https://api.steampowered.com/IAuthenticationService/%@/v1/?format=json", method];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    NSString *body = [NSString stringWithFormat:@"input_protobuf_encoded=%@", url_encode_form(b64)];
    req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    return [self httpJSONRequest:req eresult:outEResult error:outError];
}

// ---- Step 1a: Begin Passwordless QR / Steam App Login ----

- (void)beginQRLoginWithCompletion:(void (^)(NSString *_Nullable, NSError *_Nullable))completion {
    atomic_store(&_cancelled, 0);
    uint64_t myGen = atomic_fetch_add(&_authGeneration, 1) + 1;
    dispatch_semaphore_signal(self.pollWakeSem);
    self.refreshToken = nil;
    self.accountName = nil;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2PbBuf reqPb;
        p2_pb_init(&reqPb);
        p2_steam_encode_begin_auth_qr(&reqPb);
        int32_t er = 1;
        NSError *err = nil;
        NSDictionary *json = [self postSteamAuthMethod:@"BeginAuthSessionViaQR"
                                              protobuf:&reqPb
                                               eresult:&er
                                                 error:&err];
        p2_pb_free(&reqPb);
        if (atomic_load(&self->_authGeneration) != myGen) return;
        if (!json || er != 1) {
            NSError *finalErr = (er != 1) ? steam_error(er, eresult_message(er)) : (err ?: steam_error(-17, @"Could not start Steam QR sign-in."));
            fprintf(stderr, "[steam] BeginAuthSessionViaQR failed: er=%d err=%s\n", (int)er, finalErr.localizedDescription.UTF8String);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, finalErr); });
            return;
        }
        NSDictionary *resp = [json[@"response"] isKindOfClass:[NSDictionary class]] ? json[@"response"] : nil;
        NSString *cidStr = [NSString stringWithFormat:@"%@", resp[@"client_id"] ?: @"0"];
        NSString *reqB64 = resp[@"request_id"];
        NSString *urlStr = resp[@"challenge_url"];
        self->_clientID = strtoull(cidStr.UTF8String, NULL, 10);
        self->_steamID = 0;
        self.requestID = reqB64.length ? [[NSData alloc] initWithBase64EncodedString:reqB64 options:0] : nil;

        if (!self->_clientID || !self.requestID.length || !urlStr.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, steam_error(-18, @"Steam did not return a QR challenge URL."));
            });
            return;
        }
        fprintf(stderr, "[steam] QR session started: client_id=%llu\n", (unsigned long long)self->_clientID);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(urlStr, nil); });
    });
}

// ---- Step 1: Begin Steam Login ----

- (void)beginLoginWithUsername:(NSString *)username
                      password:(NSString *)password
                    completion:(void (^)(P2SteamAuthChallenge *_Nullable, NSError *_Nullable))completion {
    atomic_store(&_cancelled, 0);
    uint64_t myGen = atomic_fetch_add(&_authGeneration, 1) + 1;
    dispatch_semaphore_signal(self.pollWakeSem);
    NSString *user = [username stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!user.length || !password.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(nil, steam_error(-10, @"Please enter your Steam username and password."));
        });
        return;
    }
    self.accountName = user;
    self.refreshToken = nil;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (atomic_load(&self->_authGeneration) != myGen) return;
        // 1. Fetch RSA public key for account
        NSString *rsaURL = [NSString stringWithFormat:
            @"https://api.steampowered.com/IAuthenticationService/GetPasswordRSAPublicKey/v1/?account_name=%@",
            url_encode_form(user)];
        NSError *err = nil;
        int32_t er = 1;
        NSDictionary *rsaJson = [self httpJSONRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:rsaURL]]
                                              eresult:&er
                                                error:&err];
        if (!rsaJson) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, err); });
            return;
        }
        NSDictionary *rsaResp = [rsaJson[@"response"] isKindOfClass:[NSDictionary class]] ? rsaJson[@"response"] : nil;
        NSString *modHex = rsaResp[@"publickey_mod"];
        NSString *expHex = rsaResp[@"publickey_exp"];
        NSString *tsStr = [NSString stringWithFormat:@"%@", rsaResp[@"timestamp"] ?: @"0"];
        if (!modHex.length || !expHex.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, steam_error(er, @"Steam did not return an encryption key. Check your username."));
            });
            return;
        }

        // 2. Encrypt password with PKCS#1 v1.5 RSA using Security.framework
        P2PbBuf der;
        p2_pb_init(&der);
        if (p2_steam_build_rsa_der(modHex.UTF8String, expHex.UTF8String, &der) != 0) {
            p2_pb_free(&der);
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, steam_error(-11, @"Failed to parse Steam RSA key."));
            });
            return;
        }
        NSData *derData = [NSData dataWithBytes:der.data length:der.len];
        p2_pb_free(&der);

        NSDictionary *keyAttrs = @{
            (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
            (__bridge id)kSecAttrKeyClass: (__bridge id)kSecAttrKeyClassPublic,
        };
        CFErrorRef secErr = NULL;
        SecKeyRef pubKey = SecKeyCreateWithData((__bridge CFDataRef)derData, (__bridge CFDictionaryRef)keyAttrs, &secErr);
        if (!pubKey) {
            NSString *msg = secErr ? [(__bridge NSError *)secErr localizedDescription] : @"Could not construct RSA key.";
            if (secErr) CFRelease(secErr);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, steam_error(-12, msg)); });
            return;
        }
        NSData *pwData = [password dataUsingEncoding:NSUTF8StringEncoding];
        NSData *cipher = (__bridge_transfer NSData *)SecKeyCreateEncryptedData(
            pubKey, kSecKeyAlgorithmRSAEncryptionPKCS1, (__bridge CFDataRef)pwData, &secErr);
        CFRelease(pubKey);
        if (!cipher) {
            NSString *msg = secErr ? [(__bridge NSError *)secErr localizedDescription] : @"Password encryption failed.";
            if (secErr) CFRelease(secErr);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, steam_error(-13, msg)); });
            return;
        }
        NSString *encPwB64 = [cipher base64EncodedStringWithOptions:0];

        // 3. BeginAuthSessionViaCredentials
        P2PbBuf reqPb;
        p2_pb_init(&reqPb);
        uint64_t tsVal = strtoull(tsStr.UTF8String, NULL, 10);
        p2_steam_encode_begin_auth_credentials(user.UTF8String, encPwB64.UTF8String, tsVal, &reqPb);
        NSDictionary *beginJson = [self postSteamAuthMethod:@"BeginAuthSessionViaCredentials"
                                                   protobuf:&reqPb
                                                    eresult:&er
                                                      error:&err];
        p2_pb_free(&reqPb);
        if (!beginJson) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, err); });
            return;
        }
        if (er != 1) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, steam_error(er, eresult_message(er)));
            });
            return;
        }
        NSDictionary *resp = [beginJson[@"response"] isKindOfClass:[NSDictionary class]] ? beginJson[@"response"] : nil;
        NSString *cidStr = [NSString stringWithFormat:@"%@", resp[@"client_id"] ?: @"0"];
        NSString *sidStr = [NSString stringWithFormat:@"%@", resp[@"steamid"] ?: @"0"];
        NSString *reqB64 = resp[@"request_id"];
        self->_clientID = strtoull(cidStr.UTF8String, NULL, 10);
        self->_steamID = strtoull(sidStr.UTF8String, NULL, 10);
        self.requestID = reqB64.length ? [[NSData alloc] initWithBase64EncodedString:reqB64 options:0] : nil;

        if (!self->_clientID || !self.requestID.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, steam_error(-14, @"Invalid credentials or Steam rejected the login request."));
            });
            return;
        }

        NSArray *confs = [resp[@"allowed_confirmations"] isKindOfClass:[NSArray class]] ? resp[@"allowed_confirmations"] : @[];
        BOOL hasMobileApp = NO, hasDeviceCode = NO, hasEmailCode = NO;
        NSString *emailHint = nil;
        for (NSDictionary *c in confs) {
            if (![c isKindOfClass:[NSDictionary class]]) continue;
            NSInteger ctype = [c[@"confirmation_type"] integerValue];
            if (ctype == 4) hasMobileApp = YES;
            else if (ctype == 3) hasDeviceCode = YES;
            else if (ctype == 2) {
                hasEmailCode = YES;
                if ([c[@"associated_message"] isKindOfClass:[NSString class]]) emailHint = c[@"associated_message"];
            }
        }

        P2SteamAuthChallenge *ch = [P2SteamAuthChallenge new];
        if (hasMobileApp) {
            ch.mode = P2SteamGuardModeMobileApp;
            ch.acceptsCodeFallback = hasDeviceCode;
            self->_guardCodeType = 3;
            ch.detailMessage = hasDeviceCode
                ? @"Approve this sign-in in the Steam Mobile App, or enter your 5-character Steam Guard code below."
                : @"Open the Steam Mobile App on your phone and approve this sign-in request.";
        } else if (hasDeviceCode) {
            ch.mode = P2SteamGuardModeDeviceCode;
            ch.acceptsCodeFallback = YES;
            self->_guardCodeType = 3;
            ch.detailMessage = @"Enter the 5-character code from your Steam Guard Mobile Authenticator.";
        } else if (hasEmailCode) {
            ch.mode = P2SteamGuardModeEmailCode;
            ch.acceptsCodeFallback = YES;
            self->_guardCodeType = 2;
            ch.detailMessage = emailHint.length
                ? [NSString stringWithFormat:@"Enter the 5-character Steam Guard code sent to %@.", emailHint]
                : @"Enter the 5-character Steam Guard code sent to your email.";
        } else {
            ch.mode = P2SteamGuardModeNone;
            ch.detailMessage = @"Finishing sign-in...";
        }

        dispatch_async(dispatch_get_main_queue(), ^{ completion(ch, nil); });
    });
}

// ---- Step 2a: Submit 5-char Steam Guard code ----

- (void)submitGuardCode:(NSString *)code completion:(void (^)(NSError *_Nullable))completion {
    NSString *trimmed = [[code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if (trimmed.length < 4) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(steam_error(-15, @"Please enter your 5-character Steam Guard code."));
        });
        return;
    }
    uint64_t cid = self->_clientID;
    uint64_t sid = self->_steamID;
    int32_t ctype = self->_guardCodeType ? self->_guardCodeType : 3;
    // Run on a concurrent queue so this is NEVER blocked behind PollAuthSessionStatus!
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        P2PbBuf pb;
        p2_pb_init(&pb);
        p2_steam_encode_update_guard_code(cid, sid, trimmed.UTF8String, ctype, &pb);
        int32_t er = 1;
        NSError *err = nil;
        NSDictionary *json = [self postSteamAuthMethod:@"UpdateAuthSessionWithSteamGuardCode"
                                              protobuf:&pb
                                               eresult:&er
                                                 error:&err];
        p2_pb_free(&pb);
        if (!json || er != 1) {
            NSError *finalErr = (er != 1) ? steam_error(er, eresult_message(er)) : err;
            fprintf(stderr, "[steam] UpdateAuthSessionWithSteamGuardCode failed: er=%d err=%s\n",
                    (int)er, finalErr.localizedDescription.UTF8String);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(finalErr); });
            return;
        }
        fprintf(stderr, "[steam] Steam Guard code accepted (ctype=%d)\n", (int)ctype);
        [self wakeAuthPoll];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
    });
}

// ---- Step 2b: Poll for refresh_token ----

- (void)pollUntilAuthenticatedWithStatus:(void (^_Nullable)(NSString *))statusBlock
                        challengeRefresh:(void (^_Nullable)(NSString *))refreshBlock
                              completion:(void (^)(NSError *_Nullable))completion {
    uint64_t myGen = atomic_load(&_authGeneration);
    NSData *reqID = [self.requestID copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int consecutiveNetErrs = 0;
        BOOL announcedInteraction = NO;
        for (int attempt = 0; attempt < 240; ++attempt) {
            if (atomic_load(&self->_cancelled) || atomic_load(&self->_authGeneration) != myGen) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(steam_error(-999, @"Cancelled."));
                });
                return;
            }
            P2PbBuf pb;
            p2_pb_init(&pb);
            p2_steam_encode_poll_auth_status(self->_clientID, reqID.bytes, reqID.length, &pb);
            int32_t er = 1;
            NSError *err = nil;
            NSDictionary *json = [self postSteamAuthMethod:@"PollAuthSessionStatus"
                                                  protobuf:&pb
                                                   eresult:&er
                                                     error:&err];
            p2_pb_free(&pb);

            if (atomic_load(&self->_cancelled) || atomic_load(&self->_authGeneration) != myGen) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(steam_error(-999, @"Cancelled."));
                });
                return;
            }

            // Switching to the Steam Mobile App backgrounds iOS and drops in-flight sockets
            // (-1005 NetworkConnectionLost / -1001 TimedOut / etc.). Retry seamlessly instead
            // of aborting the auth session!
            if (!json || er == 20) {
                consecutiveNetErrs++;
                fprintf(stderr, "[steam] PollAuthSessionStatus transient error (%d/25): er=%d err=%s\n",
                        consecutiveNetErrs, (int)er, err.localizedDescription.UTF8String);
                if (consecutiveNetErrs >= 25) {
                    NSError *finalErr = (er != 1) ? steam_error(er, eresult_message(er))
                                                  : (err ?: steam_error(-19, @"Lost connection to Steam while waiting for approval."));
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(finalErr); });
                    return;
                }
                dispatch_semaphore_wait(self.pollWakeSem, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC));
                continue;
            }
            consecutiveNetErrs = 0;

            if (er != 1) {
                fprintf(stderr, "[steam] PollAuthSessionStatus fatal er=%d\n", (int)er);
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(steam_error(er, eresult_message(er)));
                });
                return;
            }
            NSDictionary *resp = [json[@"response"] isKindOfClass:[NSDictionary class]] ? json[@"response"] : nil;
            id newCIDObj = resp[@"new_client_id"];
            if (newCIDObj) {
                uint64_t nextCID = strtoull([NSString stringWithFormat:@"%@", newCIDObj].UTF8String, NULL, 10);
                if (nextCID) self->_clientID = nextCID;
            }
            NSString *newURL = [resp[@"new_challenge_url"] isKindOfClass:[NSString class]] ? resp[@"new_challenge_url"] : nil;
            if (newURL.length && refreshBlock) {
                dispatch_async(dispatch_get_main_queue(), ^{ refreshBlock(newURL); });
            }
            if ([resp[@"had_remote_interaction"] boolValue] && !announcedInteraction) {
                announcedInteraction = YES;
                if (statusBlock) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        statusBlock(@"Opened in Steam app — tap Approve to continue");
                    });
                }
            }
            NSString *rt = [resp[@"refresh_token"] isKindOfClass:[NSString class]] ? resp[@"refresh_token"] : nil;
            NSString *acct = [resp[@"account_name"] isKindOfClass:[NSString class]] ? resp[@"account_name"] : nil;
            if (acct.length) self.accountName = acct;
            if (rt.length) {
                self.refreshToken = rt;
                if (!self->_steamID) {
                    self->_steamID = extract_steamid_from_jwt(rt);
                }
                rt_ios_record_steam_identity(self->_steamID, self.accountName.UTF8String);
                fprintf(stderr, "[steam] Authenticated as '%s' (steamid=%llu)\n",
                        self.accountName.UTF8String ?: "", (unsigned long long)self->_steamID);
                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
                return;
            }
            if (statusBlock && attempt == 0 && !announcedInteraction) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    statusBlock(@"Waiting for Steam approval...");
                });
            }
            dispatch_semaphore_wait(self.pollWakeSem, dispatch_time(DISPATCH_TIME_NOW, 2000 * NSEC_PER_MSEC));
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(steam_error(-16, @"Timed out waiting for Steam confirmation."));
        });
    });
}

// ---- Steam CM WebSocket helpers ----

static void cm_multi_cb(void *ctx, const uint8_t *pkt_bytes, size_t pkt_len) {
    P2SteamClient *client = (__bridge P2SteamClient *)ctx;
    P2SteamPacket sub;
    if (p2_steam_unpack_msg(pkt_bytes, pkt_len, &sub) == 0) {
        [client dispatchSinglePacket:&sub];
    }
}

- (void)handleRawWSFrame:(NSData *)data {
    P2SteamPacket pkt;
    if (p2_steam_unpack_msg(data.bytes, data.length, &pkt) != 0) return;
    if (pkt.emsg == P2_EMSG_MULTI) {
        p2_steam_unpack_multi(pkt.body, pkt.body_len, cm_multi_cb, (__bridge void *)self);
        return;
    }
    [self dispatchSinglePacket:&pkt];
}

- (void)dispatchSinglePacket:(const P2SteamPacket *)pkt {
    NSData *bodyCopy = [NSData dataWithBytes:pkt->body length:pkt->body_len];
    P2SteamPacket copy = *pkt;
    copy.body = bodyCopy.bytes;
    copy.body_len = bodyCopy.length;

    dispatch_async(self.cmLock, ^{
        if (copy.steamid && !self->_steamID) self->_steamID = copy.steamid;
        if (copy.sessionid && !self->_sessionID) self->_sessionID = copy.sessionid;

        if (copy.jobid_target) {
            NSNumber *jkey = @(copy.jobid_target);
            void (^jcb)(NSData *, int32_t) = self.jobWaiters[jkey];
            if (jcb) {
                [self.jobWaiters removeObjectForKey:jkey];
                jcb(bodyCopy, copy.eresult);
                return;
            }
        }
        NSNumber *ekey = @(copy.emsg);
        void (^ecb)(P2SteamPacket) = self.emsgWaiters[ekey];
        if (ecb) {
            [self.emsgWaiters removeObjectForKey:ekey];
            ecb(copy);
        }
    });
}

- (void)pumpWSReceive {
    NSURLSessionWebSocketTask *ws = self.wsTask;
    if (!ws || atomic_load(&_cancelled)) return;
    __weak typeof(self) weakSelf = self;
    [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *msg, NSError *err) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || atomic_load(&strongSelf->_cancelled)) return;
        if (err) {
            return;
        }
        if (msg.type == NSURLSessionWebSocketMessageTypeData && msg.data.length) {
            [strongSelf handleRawWSFrame:msg.data];
        }
        [strongSelf pumpWSReceive];
    }];
}

- (BOOL)sendCMPacket:(uint32_t)emsg
               jobID:(uint64_t)jobID
       targetJobName:(const char *_Nullable)targetJobName
                body:(const uint8_t *_Nullable)body
             bodyLen:(size_t)bodyLen
               error:(NSError **)outError {
    P2PbBuf pkt;
    p2_pb_init(&pkt);
    uint64_t sid = self->_steamID ? self->_steamID : 0x0110000100000000ULL;
    if (p2_steam_pack_msg(&pkt, emsg, sid, self->_sessionID, jobID, targetJobName, body, bodyLen) != 0) {
        p2_pb_free(&pkt);
        if (outError) *outError = steam_error(-20, @"Failed to encode Steam packet.");
        return NO;
    }
    NSData *payload = [NSData dataWithBytes:pkt.data length:pkt.len];
    p2_pb_free(&pkt);

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *sendErr = nil;
    NSURLSessionWebSocketMessage *msg = [[NSURLSessionWebSocketMessage alloc] initWithData:payload];
    [self.wsTask sendMessage:msg completionHandler:^(NSError *e) {
        sendErr = e;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
    if (sendErr) {
        if (outError) *outError = sendErr;
        return NO;
    }
    return YES;
}

- (nullable NSData *)cmRequestEMsg:(uint32_t)reqEMsg
                        expectEMsg:(uint32_t)respEMsg
                     targetJobName:(const char *_Nullable)targetJobName
                              body:(const uint8_t *_Nullable)body
                           bodyLen:(size_t)bodyLen
                       outEResult:(int32_t *_Nullable)outEResult
                             error:(NSError **)outError {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block int32_t respER = 1;
    __block uint64_t jid = 0;

    dispatch_sync(self.cmLock, ^{
        jid = ++self->_nextJobID;
        if (targetJobName || respEMsg == P2_EMSG_SERVICE_METHOD_RESPONSE) {
            self.jobWaiters[@(jid)] = ^(NSData *b, int32_t er) {
                respData = b;
                respER = er;
                dispatch_semaphore_signal(sem);
            };
        } else {
            self.emsgWaiters[@(respEMsg)] = ^(P2SteamPacket pkt) {
                respData = [NSData dataWithBytes:pkt.body length:pkt.body_len];
                respER = pkt.eresult;
                dispatch_semaphore_signal(sem);
            };
        }
    });

    if (![self sendCMPacket:reqEMsg jobID:jid targetJobName:targetJobName body:body bodyLen:bodyLen error:outError]) {
        dispatch_sync(self.cmLock, ^{
            [self.jobWaiters removeObjectForKey:@(jid)];
            [self.emsgWaiters removeObjectForKey:@(respEMsg)];
        });
        return nil;
    }

    long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC));
    if (timedOut != 0 || atomic_load(&_cancelled)) {
        dispatch_sync(self.cmLock, ^{
            [self.jobWaiters removeObjectForKey:@(jid)];
            [self.emsgWaiters removeObjectForKey:@(respEMsg)];
        });
        if (outError) *outError = steam_error(-21, atomic_load(&_cancelled) ? @"Cancelled." : @"Timed out waiting for Steam server.");
        return nil;
    }
    if (outEResult) *outEResult = respER;
    return respData;
}

- (void)startHeartbeat {
    dispatch_async(self.cmLock, ^{
        if (self.heartbeatTimer) {
            dispatch_source_cancel(self.heartbeatTimer);
            self.heartbeatTimer = nil;
        }
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), 20 * NSEC_PER_SEC, 2 * NSEC_PER_SEC);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(t, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || atomic_load(&strongSelf->_cancelled) || !strongSelf.wsTask) return;
            [strongSelf sendCMPacket:P2_EMSG_CLIENT_HEARTBEAT jobID:0 targetJobName:NULL body:NULL bodyLen:0 error:nil];
        });
        self.heartbeatTimer = t;
        dispatch_resume(t);
    });
}

// ---- Step 3: Verify ownership, download Portal 2 + Linux depot 661, run p2_elfprep ----

- (void)downloadPortal2ToDocuments:(NSString *)documentsPath
                          progress:(void (^)(P2SteamDownloadProgress *))progressBlock
                        completion:(void (^)(NSError *_Nullable))completion {
    atomic_store(&_cancelled, 0);
    if (!self.refreshToken.length || !self.accountName.length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(steam_error(-30, @"Please sign in to Steam first."));
        });
        return;
    }

    void (^emit)(P2SteamDownloadPhase, NSString *, NSString *, double, double, uint64_t, uint64_t, uint64_t, uint64_t, double) =
        ^(P2SteamDownloadPhase phase, NSString *stage, NSString *detail,
          double frac, double pFrac, uint64_t done, uint64_t total,
          uint64_t pDone, uint64_t pTotal, double bps) {
            if (!progressBlock) return;
            P2SteamDownloadProgress *p = [P2SteamDownloadProgress new];
            p.phase = phase;
            p.stage = stage;
            p.detail = detail;
            p.fraction = fmin(fmax(frac, 0.0), 1.0);
            p.phaseFraction = fmin(fmax(pFrac, 0.0), 1.0);
            p.bytesDone = done;
            p.bytesTotal = total;
            p.phaseBytesDone = pDone;
            p.phaseBytesTotal = pTotal;
            p.bytesPerSecond = bps;
            dispatch_async(dispatch_get_main_queue(), ^{ progressBlock(p); });
        };

    __block UIBackgroundTaskIdentifier setupBgTask = UIBackgroundTaskInvalid;
    void (^endSetupBgTask)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (setupBgTask != UIBackgroundTaskInvalid) {
                UIBackgroundTaskIdentifier tid = setupBgTask;
                setupBgTask = UIBackgroundTaskInvalid;
                [UIApplication.sharedApplication endBackgroundTask:tid];
            }
        });
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        setupBgTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"L4D2SteamManifestSetup"
                                                                 expirationHandler:^{
            endSetupBgTask();
        }];
    });

    dispatch_async(self.workQueue, ^{
        @try {
        NSError *err = nil;
        emit(P2SteamDownloadPhaseConnecting, @"Connecting to Steam...", @"Finding nearest Steam content servers", 0.01, 0, 0, 0, 0, 0, 0);

        // 1. Discover CM WebSocket servers
        NSURL *cmListURL = [NSURL URLWithString:@"https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0&cmtype=websockets&maxcount=6"];
        NSDictionary *cmJson = [self httpJSONRequest:[NSURLRequest requestWithURL:cmListURL] eresult:NULL error:&err];
        NSArray *cmServers = cmJson[@"response"][@"serverlist"];
        if (![cmServers isKindOfClass:[NSArray class]] || !cmServers.count) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(err ?: steam_error(-31, @"Could not reach Steam directory servers."));
            });
            return;
        }

        // 2. Discover & rank fastest HTTPS CDN cache servers (prefer low-load SteamCache over generic CDN)
        NSURL *cdnListURL = [NSURL URLWithString:@"https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=0&max_servers=24"];
        NSDictionary *cdnJson = [self httpJSONRequest:[NSURLRequest requestWithURL:cdnListURL] eresult:NULL error:&err];
        NSMutableArray<NSDictionary *> *ranked = [NSMutableArray new];
        NSArray *rawServers = cdnJson[@"response"][@"servers"];
        if ([rawServers isKindOfClass:[NSArray class]]) {
            for (NSDictionary *s in rawServers) {
                if (![s isKindOfClass:[NSDictionary class]]) continue;
                NSString *type = s[@"type"] ?: @"";
                NSString *httpsSup = s[@"https_support"] ?: @"";
                NSString *host = s[@"vhost"] ?: s[@"host"];
                if (!host.length) continue;
                if ([httpsSup isEqualToString:@"unavailable"]) continue;
                if ([s[@"steamchinaonly"] boolValue]) continue;
                NSArray *allowedApps = s[@"allowed_app_ids"];
                if ([allowedApps isKindOfClass:[NSArray class]] && allowedApps.count > 0) continue;
                BOOL isCache = [type isEqualToString:@"SteamCache"];
                if (!isCache && ![type isEqualToString:@"CDN"]) continue;
                double load = s[@"weighted_load"] ? [s[@"weighted_load"] doubleValue] : 500.0;
                int prio = s[@"priority_class"] ? [s[@"priority_class"] intValue] : 50;
                [ranked addObject:@{@"host": host, @"cache": @(isCache ? 0 : 1), @"load": @(load), @"prio": @(prio)}];
            }
        }
        [ranked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSComparisonResult r = [a[@"cache"] compare:b[@"cache"]];
            if (r != NSOrderedSame) return r;
            r = [a[@"load"] compare:b[@"load"]];
            if (r != NSOrderedSame) return r;
            return [a[@"prio"] compare:b[@"prio"]];
        }];
        NSMutableArray<NSString *> *cdnHosts = [NSMutableArray new];
        NSMutableSet<NSString *> *seenHosts = [NSMutableSet new];
        for (NSDictionary *r in ranked) {
            NSString *h = r[@"host"];
            if (![seenHosts containsObject:h]) {
                [seenHosts addObject:h];
                [cdnHosts addObject:h];
                if (cdnHosts.count >= 12) break;
            }
        }
        if (!cdnHosts.count) {
            [cdnHosts addObject:@"cache1-lax1.steamcontent.com"];
            [cdnHosts addObject:@"fastly.cdn.steampipe.steamcontent.com"];
        }

        // 3. Connect WebSocket CM & ClientLogon
        BOOL loggedIn = NO;
        for (NSDictionary *entry in cmServers) {
            if (atomic_load(&self->_cancelled)) break;
            NSString *ep = entry[@"endpoint"];
            if (!ep.length) continue;
            NSURL *wsURL = [NSURL URLWithString:[NSString stringWithFormat:@"wss://%@/cmsocket/", ep]];
            self.wsTask = [self.httpSession webSocketTaskWithURL:wsURL];
            [self.wsTask resume];
            [self pumpWSReceive];

            P2PbBuf logon;
            p2_pb_init(&logon);
            p2_pb_field_varint(&logon, 1, 65580);      // protocol_version
            p2_pb_field_string(&logon, 6, "english");  // client_language
            p2_pb_field_varint(&logon, 7, 20);         // client_os_type
            p2_pb_field_varint(&logon, 8, 1);          // should_remember_password
            p2_pb_field_string(&logon, 50, self.accountName.UTF8String);
            p2_pb_field_string(&logon, 108, self.refreshToken.UTF8String);
            NSData *resp = [self cmRequestEMsg:P2_EMSG_CLIENT_LOGON
                                    expectEMsg:P2_EMSG_CLIENT_LOGON_RESPONSE
                                 targetJobName:NULL
                                          body:logon.data
                                       bodyLen:logon.len
                                   outEResult:NULL
                                         error:&err];
            p2_pb_free(&logon);
            if (!resp) {
                [self.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
                self.wsTask = nil;
                continue;
            }
            // Parse CMsgClientLogOnResponse field 1 (eresult)
            int32_t loginER = 0;
            P2PbReader r;
            p2_pb_reader_init(&r, resp.bytes, resp.length);
            P2PbField f;
            while (p2_pb_next(&r, &f) > 0) {
                if (f.field == 1 && f.wire == 0) loginER = (int32_t)f.varint;
            }
            if (loginER == 1) {
                fprintf(stderr, "[steam] CM ClientLogon succeeded on %s\n", ep.UTF8String);
                loggedIn = YES;
                [self startHeartbeat];
                break;
            }
            fprintf(stderr, "[steam] CM ClientLogon failed on %s: eresult=%d\n", ep.UTF8String, (int)loginER);
            err = steam_error(loginER, eresult_message(loginER));
            [self.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
            self.wsTask = nil;
        }
        if (!loggedIn) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(err ?: steam_error(-32, @"Could not sign into Steam CM server."));
            });
            return;
        }

        const SteamGameMeta *gm = current_steam_game();
        const uint32_t targetAppID = gm->app_id;
        const uint32_t targetLinuxDepotID = gm->linux_depot_id;
        const uint64_t targetLinuxManifestGID = gm->linux_manifest_gid;
        NSString *gameTitle = [NSString stringWithUTF8String:gm->display_name];

        // 4. Query PICS AppInfo for current game to discover all game + Linux depots
        emit(P2SteamDownloadPhaseConnecting, @"Checking Steam library...",
             [NSString stringWithFormat:@"Fetching %@ manifest list", gameTitle], 0.03, 0, 0, 0, 0, 0, 0);
        P2PbBuf appReq, picsReq;
        p2_pb_init(&appReq);
        p2_pb_field_varint(&appReq, 1, targetAppID);
        p2_pb_init(&picsReq);
        p2_pb_field_bytes(&picsReq, 2, appReq.data, appReq.len); // field 2 = apps (field 1 is packages!)
        p2_pb_field_varint(&picsReq, 3, 0); // meta_data_only = false
        p2_pb_field_varint(&picsReq, 5, 1); // supports_package_tokens = true
        p2_pb_free(&appReq);

        NSData *picsResp = [self cmRequestEMsg:P2_EMSG_PICS_PRODUCT_INFO_REQ
                                    expectEMsg:P2_EMSG_PICS_PRODUCT_INFO_RESP
                                 targetJobName:NULL
                                          body:picsReq.data
                                       bodyLen:picsReq.len
                                   outEResult:NULL
                                         error:&err];
        p2_pb_free(&picsReq);
        if (!picsResp) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(err); });
            return;
        }

        // Extract AppInfo text VDF buffer (field 1 = repeated AppInfo -> field 5 = buffer,
        // or fetch via https://<http_host>/appinfo/620/sha/<hex_sha>.txt.gz if Steam offloaded it)
        const uint8_t *vdfPtr = NULL;
        size_t vdfLen = 0;
        NSData *httpVdfData = nil;
        NSString *picsHttpHost = nil;
        uint8_t appSha[20] = {0};
        BOOL hasAppSha = NO;
        {
            P2PbReader r;
            p2_pb_reader_init(&r, picsResp.bytes, picsResp.length);
            P2PbField f;
            while (p2_pb_next(&r, &f) > 0) {
                if (f.field == 8 && f.wire == 2 && f.len > 0) {
                    picsHttpHost = [[NSString alloc] initWithBytes:f.bytes length:f.len encoding:NSUTF8StringEncoding];
                } else if (f.field == 1 && f.wire == 2) {
                    P2PbReader ar;
                    p2_pb_reader_init(&ar, f.bytes, f.len);
                    P2PbField af;
                    uint32_t aid = 0;
                    const uint8_t *buf = NULL;
                    size_t blen = 0;
                    uint8_t shaTmp[20] = {0};
                    BOOL gotSha = NO;
                    while (p2_pb_next(&ar, &af) > 0) {
                        if (af.field == 1 && af.wire == 0) aid = (uint32_t)af.varint;
                        else if (af.field == 4 && af.wire == 2 && af.len == 20) { memcpy(shaTmp, af.bytes, 20); gotSha = YES; }
                        else if (af.field == 5 && af.wire == 2) { buf = af.bytes; blen = af.len; }
                    }
                    if (aid == targetAppID) {
                        if (buf && blen) { vdfPtr = buf; vdfLen = blen; }
                        if (gotSha) { memcpy(appSha, shaTmp, 20); hasAppSha = YES; }
                    }
                }
            }
        }
        if ((!vdfPtr || !vdfLen) && picsHttpHost.length && hasAppSha) {
            NSString *aiURL = [NSString stringWithFormat:@"https://%@/appinfo/%u/sha/%@.txt.gz",
                               picsHttpHost, targetAppID, hex_sha1(appSha)];
            dispatch_semaphore_t asem = dispatch_semaphore_create(0);
            __block NSData *gz = nil;
            [[self.httpSession dataTaskWithURL:[NSURL URLWithString:aiURL]
                             completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                (void)r; (void)e;
                if (d.length) gz = d;
                dispatch_semaphore_signal(asem);
            }] resume];
            dispatch_semaphore_wait(asem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
            if (gz.length) {
                httpVdfData = gunzip_nsdata(gz) ?: gz;
                vdfPtr = httpVdfData.bytes;
                vdfLen = httpVdfData.length;
            }
        }
        P2SteamDepotInfo depots[32];
        size_t depotCount = 0;
        if (!vdfPtr || p2_steam_parse_app_depots((const char *)vdfPtr, vdfLen, depots, 32, &depotCount) != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(steam_error(-33, [NSString stringWithFormat:@"Failed to parse %@ depot metadata from Steam.", gameTitle]));
            });
            return;
        }

        // Verify both pinned Linux depot and at least one game data depot were found
        BOOL hasLinux = NO, hasGame = NO;
        for (size_t i = 0; i < depotCount; ++i) {
            if (depots[i].depot_id == targetLinuxDepotID) {
                depots[i].is_linux = 1;
                depots[i].manifest_gid = targetLinuxManifestGID;
                hasLinux = YES;
            } else if (!depots[i].is_linux) {
                hasGame = YES;
            }
        }
        if (!hasLinux || !hasGame) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(steam_error(-34, [NSString stringWithFormat:@"Incomplete %@ depot list from Steam.", gameTitle]));
            });
            return;
        }

        // Sort so game depots download first, then Linux depot last
        for (size_t i = 0; i < depotCount; ++i) {
            for (size_t j = i + 1; j < depotCount; ++j) {
                if (depots[i].is_linux && !depots[j].is_linux) {
                    P2SteamDepotInfo tmp = depots[i];
                    depots[i] = depots[j];
                    depots[j] = tmp;
                }
            }
        }

        // 5. Request depot decryption keys (this authoritatively verifies Steam library ownership!)
        //    and manifest request codes, then download & parse manifests for every depot.
        emit(P2SteamDownloadPhaseConnecting,
             [NSString stringWithFormat:@"Verifying %@ ownership...", gameTitle],
             @"Authorizing game & Linux depots", 0.05, 0, 0, 0, 0, 0, 0);
        uint8_t depotKeys[32][32];
        P2SteamManifest manifests[32];
        memset(manifests, 0, sizeof(manifests));
        uint64_t grandTotalBytes = 0;
        uint64_t gameTotalBytes = 0;
        uint64_t linuxTotalBytes = 0;

        for (size_t di = 0; di < depotCount; ++di) {
            if (atomic_load(&self->_cancelled)) {
                for (size_t k = 0; k < di; ++k) p2_steam_manifest_free(&manifests[k]);
                dispatch_async(dispatch_get_main_queue(), ^{ completion(steam_error(-999, @"Cancelled.")); });
                return;
            }
            uint32_t did = depots[di].depot_id;
            P2PbBuf kreq;
            p2_pb_init(&kreq);
            p2_pb_field_varint(&kreq, 1, did);
            p2_pb_field_varint(&kreq, 2, targetAppID);
            NSData *kresp = [self cmRequestEMsg:P2_EMSG_CLIENT_GET_DEPOT_KEY
                                     expectEMsg:P2_EMSG_CLIENT_GET_DEPOT_KEY_RESP
                                  targetJobName:NULL
                                           body:kreq.data
                                        bodyLen:kreq.len
                                    outEResult:NULL
                                          error:&err];
            p2_pb_free(&kreq);
            int32_t keyER = 0;
            BOOL gotKey = NO;
            if (kresp) {
                P2PbReader r;
                p2_pb_reader_init(&r, kresp.bytes, kresp.length);
                P2PbField f;
                while (p2_pb_next(&r, &f) > 0) {
                    if (f.field == 1 && f.wire == 0) keyER = (int32_t)f.varint;
                    else if (f.field == 3 && f.wire == 2 && f.len == 32) {
                        memcpy(depotKeys[di], f.bytes, 32);
                        gotKey = YES;
                    }
                }
            }
            if (!gotKey || keyER != 1) {
                for (size_t k = 0; k < di; ++k) p2_steam_manifest_free(&manifests[k]);
                NSString *msg = (keyER == 15 || keyER == 24)
                    ? [NSString stringWithFormat:@"%@ was not found in your Steam library. Sign in with the Steam account that owns %@.", gameTitle, gameTitle]
                    : [NSString stringWithFormat:@"Could not authorize %@ depot %u (%@)", gameTitle, did, eresult_message(keyER)];
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(steam_error(keyER ? keyER : -35, msg));
                });
                return;
            }

            // GetManifestRequestCode#1
            P2PbBuf mreq;
            p2_pb_init(&mreq);
            p2_pb_field_varint(&mreq, 1, targetAppID);
            p2_pb_field_varint(&mreq, 2, did);
            p2_pb_field_varint(&mreq, 3, depots[di].manifest_gid);
            p2_pb_field_string(&mreq, 4, "public");
            NSData *mresp = [self cmRequestEMsg:P2_EMSG_SERVICE_METHOD_CALL_CLIENT
                                     expectEMsg:P2_EMSG_SERVICE_METHOD_RESPONSE
                                  targetJobName:"ContentServerDirectory.GetManifestRequestCode#1"
                                           body:mreq.data
                                        bodyLen:mreq.len
                                    outEResult:NULL
                                          error:&err];
            p2_pb_free(&mreq);
            uint64_t reqCode = 0;
            if (mresp) {
                P2PbReader r;
                p2_pb_reader_init(&r, mresp.bytes, mresp.length);
                P2PbField f;
                while (p2_pb_next(&r, &f) > 0) {
                    if (f.field == 1 && f.wire == 0) reqCode = f.varint;
                }
            }

            // Download manifest from CDN
            emit(P2SteamDownloadPhaseConnecting, @"Loading manifests...",
                 [NSString stringWithFormat:@"Depot %u (%zu/%zu)", did, di + 1, depotCount],
                 0.05 + 0.03 * ((double)(di + 1) / (double)depotCount), 0, 0, 0, 0, 0, 0);
            NSData *manifestRaw = nil;
            for (NSUInteger hi = 0; hi < cdnHosts.count && !manifestRaw; ++hi) {
                NSString *murl = reqCode
                    ? [NSString stringWithFormat:@"https://%@/depot/%u/manifest/%llu/5/%llu",
                       cdnHosts[hi], did, (unsigned long long)depots[di].manifest_gid, (unsigned long long)reqCode]
                    : [NSString stringWithFormat:@"https://%@/depot/%u/manifest/%llu/5",
                       cdnHosts[hi], did, (unsigned long long)depots[di].manifest_gid];
                dispatch_semaphore_t msem = dispatch_semaphore_create(0);
                __block NSData *md = nil;
                __block NSInteger sc = 0;
                [[self.cdnSession dataTaskWithURL:[NSURL URLWithString:murl]
                                completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    (void)e;
                    if ([r isKindOfClass:[NSHTTPURLResponse class]]) sc = ((NSHTTPURLResponse *)r).statusCode;
                    if (sc == 200 && d.length) md = d;
                    dispatch_semaphore_signal(msem);
                }] resume];
                dispatch_semaphore_wait(msem, DISPATCH_TIME_FOREVER);
                manifestRaw = md;
            }
            if (!manifestRaw || p2_steam_parse_manifest(manifestRaw.bytes, manifestRaw.length, depotKeys[di], &manifests[di]) != 0) {
                for (size_t k = 0; k <= di; ++k) p2_steam_manifest_free(&manifests[k]);
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(steam_error(-36, [NSString stringWithFormat:@"Failed to download manifest for depot %u.", did]));
                });
                return;
            }
            for (size_t fi = 0; fi < manifests[di].file_count; ++fi) {
                if (depots[di].is_linux) {
                    linuxTotalBytes += manifests[di].files[fi].size;
                    grandTotalBytes += manifests[di].files[fi].size;
                } else if (should_keep_game_file(manifests[di].files[fi].path)) {
                    gameTotalBytes += manifests[di].files[fi].size;
                    grandTotalBytes += manifests[di].files[fi].size;
                }
            }
        }

        // Done with CM WebSocket once keys + manifests are downloaded!
        dispatch_async(self.cmLock, ^{
            if (self.heartbeatTimer) { dispatch_source_cancel(self.heartbeatTimer); self.heartbeatTimer = nil; }
            [self.wsTask cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
            self.wsTask = nil;
        });

        // 6. Fast parallel verification of existing files + build unified flat chunk plan
        //    (largest files first within each depot so VPKs saturate Wi-Fi in foreground AND
        //     200-chunk nsurlsessiond background batches, with zero per-file barrier stalls!)
        NSString *gameDir = [documentsPath stringByAppendingPathComponent:@"game"];
        NSString *linuxDir = [documentsPath stringByAppendingPathComponent:@"linux"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:linuxDir withIntermediateDirectories:YES attributes:nil error:nil];

        emit(P2SteamDownloadPhaseConnecting, @"Checking existing files...",
             @"Verifying local files for fast resume", 0.08, 0, 0, grandTotalBytes, 0, gameTotalBytes, 0);

        NSData *vp = [NSData dataWithContentsOfFile:verified_file_path(documentsPath)];
        id vobj = vp.length ? [NSPropertyListSerialization propertyListWithData:vp options:0 format:NULL error:nil] : nil;
        NSDictionary *verifiedMap = [vobj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)vobj : @{};

        typedef struct {
            uint32_t depot_idx;
            uint32_t manifest_file_idx;
            uint64_t size;
            uint8_t is_linux;
            uint8_t already_valid;
        } CandFile;

        size_t totalCand = 0;
        for (size_t di = 0; di < depotCount; ++di) totalCand += manifests[di].file_count;
        CandFile *cands = calloc(MAX((size_t)1, totalCand), sizeof(CandFile));
        size_t candCount = 0;
        for (size_t di = 0; di < depotCount; ++di) {
            BOOL isLinux = depots[di].is_linux != 0;
            for (size_t fi = 0; fi < manifests[di].file_count; ++fi) {
                const P2ManifestFile *mf = &manifests[di].files[fi];
                if (!isLinux && !should_keep_game_file(mf->path)) continue;
                cands[candCount].depot_idx = (uint32_t)di;
                cands[candCount].manifest_file_idx = (uint32_t)fi;
                cands[candCount].size = mf->size;
                cands[candCount].is_linux = isLinux ? 1 : 0;
                cands[candCount].already_valid = 0;
                candCount++;
            }
        }

        // Parallel 6-way pre-scan of existing files (instant via verified ledger, SHA-1 fallback otherwise)
        P2SteamManifest *manifestsPtr = manifests;
        dispatch_apply(candCount, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t idx) {
            if (atomic_load(&self->_cancelled)) return;
            CandFile *cf = &cands[idx];
            const P2ManifestFile *mf = &manifestsPtr[cf->depot_idx].files[cf->manifest_file_idx];
            NSString *relNS = [NSString stringWithUTF8String:mf->path];
            NSString *dstPath = [(cf->is_linux ? linuxDir : gameDir) stringByAppendingPathComponent:relNS];
            struct stat st;
            if (stat(dstPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) ||
                (uint64_t)st.st_size != mf->size) {
                return;
            }
            NSString *vkey = [NSString stringWithFormat:@"%d:%s", (int)cf->is_linux, mf->path];
            NSArray *entry = verifiedMap[vkey];
            if ([entry isKindOfClass:[NSArray class]] && entry.count == 2 &&
                [entry[0] unsignedLongLongValue] == mf->size &&
                [entry[1] longLongValue] == (long long)st.st_mtime) {
                cf->already_valid = 1;
                return;
            }
            if (file_matches_sha1(dstPath, mf->size, mf->sha_content)) {
                cf->already_valid = 1;
            }
        });

        if (atomic_load(&self->_cancelled)) {
            free(cands);
            for (size_t di = 0; di < depotCount; ++di) p2_steam_manifest_free(&manifests[di]);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(steam_error(-999, @"Download cancelled.")); });
            return;
        }

        // Sort remaining candidates: game depots first, Linux last; largest files first within each group!
        size_t needFiles = 0;
        size_t needChunks = 0;
        uint64_t initDone = 0, initGameDone = 0, initLinuxDone = 0;
        for (size_t i = 0; i < candCount; ++i) {
            if (cands[i].already_valid) {
                initDone += cands[i].size;
                if (cands[i].is_linux) initLinuxDone += cands[i].size;
                else initGameDone += cands[i].size;
            } else {
                const P2ManifestFile *mf = &manifests[cands[i].depot_idx].files[cands[i].manifest_file_idx];
                if (mf->chunk_count == 0) {
                    // Create empty 0-byte file immediately
                    NSString *relNS = [NSString stringWithUTF8String:mf->path];
                    NSString *dstPath = [(cands[i].is_linux ? linuxDir : gameDir) stringByAppendingPathComponent:relNS];
                    [fm createDirectoryAtPath:dstPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                    int efd = open(dstPath.fileSystemRepresentation, O_CREAT | O_WRONLY | O_TRUNC, 0644);
                    if (efd >= 0) close(efd);
                    cands[i].already_valid = 1;
                } else {
                    needFiles++;
                    needChunks += mf->chunk_count;
                }
            }
        }

        // Compact & sort pending candidate indices
        uint32_t *order = calloc(MAX((size_t)1, needFiles), sizeof(uint32_t));
        size_t oi = 0;
        for (size_t i = 0; i < candCount; ++i) {
            if (!cands[i].already_valid) order[oi++] = (uint32_t)i;
        }
        qsort_b(order, needFiles, sizeof(uint32_t), ^int(const void *a, const void *b) {
            const CandFile *ca = &cands[*(const uint32_t *)a];
            const CandFile *cb = &cands[*(const uint32_t *)b];
            if (ca->is_linux != cb->is_linux) return (int)ca->is_linux - (int)cb->is_linux;
            if (ca->size != cb->size) return (cb->size > ca->size) ? 1 : -1;
            return 0;
        });

        P2PlanDepot planDepots[32];
        memset(planDepots, 0, sizeof(planDepots));
        for (size_t di = 0; di < depotCount; ++di) {
            planDepots[di].depot_id = depots[di].depot_id;
            planDepots[di].is_linux = depots[di].is_linux ? 1 : 0;
            memcpy(planDepots[di].key, depotKeys[di], 32);
        }

        P2PlanFile *planFiles = calloc(MAX((size_t)1, needFiles), sizeof(P2PlanFile));
        P2PlanChunk *planChunks = calloc(MAX((size_t)1, needChunks), sizeof(P2PlanChunk));
        uint32_t chunkPos = 0;
        for (size_t i = 0; i < needFiles; ++i) {
            const CandFile *cf = &cands[order[i]];
            const P2ManifestFile *mf = &manifests[cf->depot_idx].files[cf->manifest_file_idx];
            P2PlanFile *pf = &planFiles[i];
            pf->depot_idx = cf->depot_idx;
            pf->total_chunks = (uint32_t)mf->chunk_count;
            pf->remaining_chunks = (uint32_t)mf->chunk_count;
            pf->file_size = mf->size;
            pf->is_linux = cf->is_linux;
            memcpy(pf->sha_content, mf->sha_content, 20);
            pf->rel_path = strdup(mf->path);
            NSString *relNS = [NSString stringWithUTF8String:mf->path];
            NSString *dst = [(cf->is_linux ? linuxDir : gameDir) stringByAppendingPathComponent:relNS];
            NSString *part = [dst stringByAppendingString:@".p2part"];
            pf->dst_path = strdup(dst.fileSystemRepresentation);
            pf->part_path = strdup(part.fileSystemRepresentation);
            for (size_t ci = 0; ci < mf->chunk_count; ++ci) {
                P2PlanChunk *pc = &planChunks[chunkPos++];
                pc->file_idx = (uint32_t)i;
                pc->depot_idx = cf->depot_idx;
                pc->offset = mf->chunks[ci].offset;
                pc->cb_original = mf->chunks[ci].cb_original;
                pc->cb_compressed = mf->chunks[ci].cb_compressed;
                memcpy(pc->sha, mf->chunks[ci].sha, 20);
            }
        }
        free(order);
        free(cands);
        for (size_t di = 0; di < depotCount; ++di) p2_steam_manifest_free(&manifests[di]);

        fprintf(stderr, "[steam-bg] Starting hybrid download: %zu files, %u chunks (%.1f MB already on disk / %.1f MB total, top CDN=%s)\n",
                needFiles, chunkPos, (double)initDone / 1048576.0, (double)grandTotalBytes / 1048576.0,
                cdnHosts.firstObject.UTF8String ?: "");

        [P2SteamDownloadEngine.shared startWithDocuments:documentsPath
                                                  gameID:[NSString stringWithUTF8String:gm->game_id]
                                               gameTitle:gameTitle
                                                cdnHosts:cdnHosts
                                                  depots:planDepots
                                              depotCount:(uint32_t)depotCount
                                                   files:planFiles
                                               fileCount:(uint32_t)needFiles
                                                  chunks:planChunks
                                              chunkCount:chunkPos
                                         grandTotalBytes:grandTotalBytes
                                          gameTotalBytes:gameTotalBytes
                                         linuxTotalBytes:linuxTotalBytes
                                        initialBytesDone:initDone
                                    initialGameBytesDone:initGameDone
                                   initialLinuxBytesDone:initLinuxDone
                                                progress:progressBlock
                                              completion:completion];
        } @finally {
            endSetupBgTask();
        }
    });
}

@end
#endif
