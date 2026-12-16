// Left 4 Dead 2 iOS Local Multiplayer — Bonjour P2P + UDP LAN Discovery & Liquid Glass Squad UI.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import "l4d2_lan_mp.h"
#import "l4d2_identity.h"
#import "p2_haptics.h"
#import "p2_settings_sheet.h"
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static NSString *const kLanServiceType = @"_l4d2lan._udp.";
static NSString *const kLastDirectIPKey = @"L4D2LastDirectIP";
static const uint16_t kDefaultGamePort = 27015;
static const uint16_t kBeaconPort      = 27029;
static NSString *const kLanUpdatedNote = @"L4D2LanSessionsUpdated";

// ---- Complete 14-Campaign Left 4 Dead 2 Official Catalog ----

typedef struct {
    const char *map;
    const char *title;
} L4D2Chapter;

typedef struct {
    const char *name;
    const char *tag;
    int count;
    L4D2Chapter chapters[5];
} L4D2Campaign;

static const L4D2Campaign kCampaigns[] = {
    {"Dead Center", "L4D2", 4, {
        {"c1m1_hotel", "1. The Hotel"},
        {"c1m2_streets", "2. The Streets"},
        {"c1m3_mall", "3. The Mall"},
        {"c1m4_atrium", "4. The Atrium (Finale)"},
    }},
    {"Dark Carnival", "L4D2", 5, {
        {"c2m1_highway", "1. The Highway"},
        {"c2m2_fairgrounds", "2. The Fairgrounds"},
        {"c2m3_coaster", "3. The Coaster"},
        {"c2m4_barns", "4. The Barns"},
        {"c2m5_concert", "5. The Concert (Finale)"},
    }},
    {"Swamp Fever", "L4D2", 4, {
        {"c3m1_plankcountry", "1. Plank Country"},
        {"c3m2_swamp", "2. The Swamp"},
        {"c3m3_shantytown", "3. Shanty Town"},
        {"c3m4_plantation", "4. The Plantation (Finale)"},
    }},
    {"Hard Rain", "L4D2", 5, {
        {"c4m1_milltown_a", "1. Milltown"},
        {"c4m2_sugarmill_a", "2. The Sugar Mill"},
        {"c4m3_sugarmill_b", "3. Mill Escape"},
        {"c4m4_milltown_b", "4. Return to Town"},
        {"c4m5_milltown_escape", "5. Town Escape (Finale)"},
    }},
    {"The Parish", "L4D2", 5, {
        {"c5m1_waterfront", "1. The Waterfront"},
        {"c5m2_park", "2. The Park"},
        {"c5m3_cemetery", "3. The Cemetery"},
        {"c5m4_quarter", "4. The Quarter"},
        {"c5m5_bridge", "5. The Bridge (Finale)"},
    }},
    {"The Passing", "DLC", 3, {
        {"c6m1_riverbank", "1. The Riverbank"},
        {"c6m2_bedlam", "2. The Underground"},
        {"c6m3_port", "3. The Port (Finale)"},
    }},
    {"The Sacrifice", "L4D1", 3, {
        {"c7m1_docks", "1. The Docks"},
        {"c7m2_barge", "2. The Barge"},
        {"c7m3_port", "3. The Port (Finale)"},
    }},
    {"No Mercy", "L4D1", 5, {
        {"c8m1_apartment", "1. The Apartments"},
        {"c8m2_subway", "2. The Subway"},
        {"c8m3_sewers", "3. The Sewer"},
        {"c8m4_interior", "4. The Hospital"},
        {"c8m5_rooftop", "5. Rooftop Finale"},
    }},
    {"Crash Course", "L4D1", 2, {
        {"c9m1_alleys", "1. The Alleys"},
        {"c9m2_lots", "2. The Truck Depot (Finale)"},
    }},
    {"Death Toll", "L4D1", 5, {
        {"c10m1_caves", "1. The Turnpike"},
        {"c10m2_drainage", "2. The Drains"},
        {"c10m3_ranchhouse", "3. The Church"},
        {"c10m4_mainstreet", "4. The Town"},
        {"c10m5_houseboat", "5. Boathouse Finale"},
    }},
    {"Dead Air", "L4D1", 5, {
        {"c11m1_greenhouse", "1. The Greenhouse"},
        {"c11m2_offices", "2. The Crane"},
        {"c11m3_garage", "3. The Construction Site"},
        {"c11m4_terminal", "4. The Terminal"},
        {"c11m5_runway", "5. Runway Finale"},
    }},
    {"Blood Harvest", "L4D1", 5, {
        {"c12m1_hilltop", "1. The Woods"},
        {"c12m2_traintunnel", "2. The Tunnel"},
        {"c12m3_bridge", "3. The Bridge"},
        {"c12m4_barn", "4. The Train Station"},
        {"c12m5_cornfield", "5. Farmhouse Finale"},
    }},
    {"Cold Stream", "DLC", 4, {
        {"c13m1_alpinecreek", "1. Alpine Creek"},
        {"c13m2_southpinestream", "2. South Pine Stream"},
        {"c13m3_memorialbridge", "3. Memorial Bridge"},
        {"c13m4_cutthroatcreek", "4. Cut-throat Creek (Finale)"},
    }},
    {"The Last Stand", "DLC", 2, {
        {"c14m1_junkyard", "1. The Junkyard"},
        {"c14m2_lighthouse", "2. Lighthouse Finale"},
    }},
};
static const int kCampaignCount = (int)(sizeof(kCampaigns) / sizeof(*kCampaigns));

static int mode_max_players(NSString *mode) {
    NSString *m = mode.lowercaseString;
    if ([m isEqualToString:@"versus"] || [m isEqualToString:@"scavenge"] || [m isEqualToString:@"teamversus"] || [m isEqualToString:@"teamscavenge"]) {
        return 8;
    }
    return 4;
}

static NSString *campaign_label_for_map(NSString *mapName) {
    if (!mapName.length) return @"Custom Map";
    for (int i = 0; i < kCampaignCount; ++i) {
        for (int j = 0; j < kCampaigns[i].count; ++j) {
            if (strcasecmp(kCampaigns[i].chapters[j].map, mapName.UTF8String) == 0) {
                return [NSString stringWithFormat:@"%s · %s", kCampaigns[i].name, kCampaigns[i].chapters[j].title];
            }
        }
    }
    return mapName;
}

static NSString *local_ipv4_address(void) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return @"";
    NSString *wifi = nil, *other = nil;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        unsigned flags = ifa->ifa_flags;
        if (!(flags & IFF_UP) || (flags & IFF_LOOPBACK)) continue;
        char buf[INET_ADDRSTRLEN] = "";
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) continue;
        NSString *ip = [NSString stringWithUTF8String:buf];
        NSString *name = ifa->ifa_name ? [NSString stringWithUTF8String:ifa->ifa_name] : @"";
        if ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"]) {
            wifi = ip;
            break;
        }
        if ([name hasPrefix:@"bridge"] || [name hasPrefix:@"ap"] || [name hasPrefix:@"awdl"]) {
            if (!other) other = ip;
        } else if (!other) {
            other = ip;
        }
    }
    freeifaddrs(ifap);
    return wifi ?: (other ?: @"");
}

static BOOL is_own_ipv4(NSString *ip) {
    if (!ip.length) return NO;
    if ([ip isEqualToString:@"127.0.0.1"]) return YES;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return NO;
    BOOL match = NO;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        char buf[INET_ADDRSTRLEN] = "";
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf)) && !strcmp(buf, ip.UTF8String)) {
            match = YES;
            break;
        }
    }
    freeifaddrs(ifap);
    return match;
}

static UIImage *make_lan_qr_image(NSString *text, CGFloat sizePx) {
    if (!text.length) return nil;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [filter setValue:data forKey:@"inputMessage"];
    [filter setValue:@"M" forKey:@"inputCorrectionLevel"];
    CIImage *ci = filter.outputImage;
    if (!ci) return nil;
    CGFloat scale = sizePx / MAX(1.0, ci.extent.size.width);
    CIImage *scaled = [ci imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CIContext *ctx = [CIContext contextWithOptions:nil];
    CGImageRef cg = [ctx createCGImage:scaled fromRect:scaled.extent];
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return img;
}

// ---- Discovered Nearby LAN Session Model ----

@interface L4D2LanSession : NSObject
@property (nonatomic, copy) NSString *sessionKey;
@property (nonatomic, copy) NSString *hostName;
@property (nonatomic, copy) NSString *ipAddress;
@property (nonatomic) uint16_t port;
@property (nonatomic, copy) NSString *mapName;
@property (nonatomic, copy) NSString *mode;
@property (nonatomic, copy) NSString *difficulty;
@property (nonatomic) int players;
@property (nonatomic) int maxPlayers;
@property (nonatomic) int pingMs;
@property (nonatomic) NSTimeInterval lastSeen;
@property (nonatomic) BOOL fromBonjour;
@end

@implementation L4D2LanSession
@end

// ---- L4D2LanManager (Bonjour + UDP Broadcast + Source A2S_INFO Probe) ----

@interface L4D2LanManager : NSObject <NSNetServiceDelegate, NSNetServiceBrowserDelegate>
@property (nonatomic, readonly) BOOL hosting;
@property (nonatomic, readonly) NSString *hostedMap;
@property (nonatomic, readonly) NSString *hostedMode;
@property (nonatomic, readonly) NSString *hostedDifficulty;
@property (nonatomic, readonly) uint16_t hostedPort;
+ (instancetype)shared;
- (void)startDiscovery;
- (NSArray<L4D2LanSession *> *)sessionsSnapshot;
- (void)startHostingMap:(NSString *)map mode:(NSString *)mode difficulty:(NSString *)difficulty;
- (void)stopHostingAndDisconnect:(BOOL)disconnect;
- (void)joinAddress:(NSString *)ip port:(uint16_t)port;
@end

@implementation L4D2LanManager {
    dispatch_queue_t _netQueue;
    NSNetService *_publishedService;
    NSNetServiceBrowser *_browser;
    NSMutableSet<NSNetService *> *_resolving;
    NSMutableDictionary<NSString *, L4D2LanSession *> *_sessions;
    int _udpSock;
    dispatch_source_t _udpReadSrc;
    dispatch_source_t _tickTimer;
    BOOL _discoveryStarted;
    BOOL _hosting;
    NSString *_hostedMap;
    NSString *_hostedMode;
    NSString *_hostedDifficulty;
    uint16_t _hostedPort;
    uint64_t _hostInstanceID;
    int _cachedNearbyCount;
}

+ (instancetype)shared {
    static L4D2LanManager *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ inst = [[L4D2LanManager alloc] init]; });
    return inst;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _netQueue = dispatch_queue_create("com.l4d2.lan.mp", DISPATCH_QUEUE_SERIAL);
    _resolving = [NSMutableSet new];
    _sessions = [NSMutableDictionary new];
    _udpSock = -1;
    _hostedPort = kDefaultGamePort;
    _hostedMap = @"c1m1_hotel";
    _hostedMode = @"coop";
    _hostedDifficulty = @"Normal";
    _hostInstanceID = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    return self;
}

- (BOOL)hosting { return _hosting; }
- (NSString *)hostedMap { return _hostedMap ?: @"c1m1_hotel"; }
- (NSString *)hostedMode { return _hostedMode ?: @"coop"; }
- (NSString *)hostedDifficulty { return _hostedDifficulty ?: @"Normal"; }
- (uint16_t)hostedPort { return _hostedPort; }

- (int)nearbyCount {
    return _cachedNearbyCount;
}

- (NSArray<L4D2LanSession *> *)sessionsSnapshot {
    __block NSArray<L4D2LanSession *> *result = @[];
    dispatch_sync(_netQueue, ^{
        NSMutableArray<L4D2LanSession *> *list = [NSMutableArray new];
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        for (L4D2LanSession *s in _sessions.allValues) {
            if (now - s.lastSeen <= 8.0) [list addObject:s];
        }
        [list sortUsingComparator:^NSComparisonResult(L4D2LanSession *a, L4D2LanSession *b) {
            return [a.hostName localizedCaseInsensitiveCompare:b.hostName];
        }];
        result = [list copy];
    });
    return result;
}

- (void)notifyUpdated {
    __block int count = 0;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    for (L4D2LanSession *s in _sessions.allValues) {
        if (now - s.lastSeen <= 8.0) count++;
    }
    _cachedNearbyCount = count;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:kLanUpdatedNote object:nil];
    });
}

- (void)startDiscovery {
    dispatch_async(_netQueue, ^{
        if (_discoveryStarted) return;
        _discoveryStarted = YES;

        // 1. Start UDP broadcast listener on port 27029 (works across Wi-Fi, Hotspot, and Mac↔iOS!)
        int fd = socket(AF_INET, SOCK_DGRAM, 0);
        if (fd >= 0) {
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
            setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
            int flags = fcntl(fd, F_GETFL, 0);
            if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_port = htons(kBeaconPort);
            addr.sin_addr.s_addr = htonl(INADDR_ANY);
            if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
                _udpSock = fd;
                _udpReadSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _netQueue);
                __weak typeof(self) weakSelf = self;
                dispatch_source_set_event_handler(_udpReadSrc, ^{
                    [weakSelf drainUDPPackets];
                });
                dispatch_resume(_udpReadSrc);
                fprintf(stderr, "[lan] UDP discovery beacon listening on port %u\n", kBeaconPort);
            } else {
                fprintf(stderr, "[lan] UDP bind port %u failed: %s\n", kBeaconPort, strerror(errno));
                // Keep unbound socket for sending broadcasts
                _udpSock = fd;
            }
        }

        // 2. Start Bonjour NSNetServiceBrowser with Peer-to-Peer Wi-Fi enabled!
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_browser = [[NSNetServiceBrowser alloc] init];
            self->_browser.includesPeerToPeer = YES;
            self->_browser.delegate = self;
            [self->_browser searchForServicesOfType:kLanServiceType inDomain:@"local."];
            fprintf(stderr, "[lan] Bonjour browsing %s (includesPeerToPeer=YES)\n", kLanServiceType.UTF8String);
        });

        // 3. Periodic tick (1.2s): broadcast beacon if hosting, sync live map, prune stale peers
        _tickTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _netQueue);
        dispatch_source_set_timer(_tickTimer, DISPATCH_TIME_NOW, (uint64_t)(1.2 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_tickTimer, ^{
            [weakSelf periodicTick];
        });
        dispatch_resume(_tickTimer);
    });
}

- (NSDictionary<NSString *, NSData *> *)buildTXTRecord {
    NSMutableDictionary<NSString *, NSData *> *dict = [NSMutableDictionary new];
    void (^put)(NSString *, NSString *) = ^(NSString *k, NSString *v) {
        if (v.length) dict[k] = [v dataUsingEncoding:NSUTF8StringEncoding];
    };
    put(@"host", [NSString stringWithUTF8String:rt_ios_player_name()]);
    put(@"map", self.hostedMap);
    put(@"mode", self.hostedMode);
    put(@"diff", self.hostedDifficulty);
    put(@"port", [NSString stringWithFormat:@"%u", (unsigned)_hostedPort]);
    put(@"max", [NSString stringWithFormat:@"%d", MAX(4, rt_ios_engine_max_clients())]);
    put(@"id", [NSString stringWithFormat:@"%llx", (unsigned long long)_hostInstanceID]);
    put(@"ver", @"1");
    return dict;
}

- (void)sendUDPBeacon {
    if (_udpSock < 0 || !_hosting) return;
    NSDictionary *payload = @{
        @"magic": @"L4D2LAN1",
        @"id": [NSString stringWithFormat:@"%llx", (unsigned long long)_hostInstanceID],
        @"host": [NSString stringWithUTF8String:rt_ios_player_name()],
        @"map": self.hostedMap,
        @"mode": self.hostedMode,
        @"diff": self.hostedDifficulty,
        @"port": @(_hostedPort),
        @"players": @(1),
        @"max": @(MAX(4, rt_ios_engine_max_clients())),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json.length) return;

    // Broadcast on 255.255.255.255 AND every active IPv4 interface's subnet broadcast address!
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(kBeaconPort);
    dst.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    (void)sendto(_udpSock, json.bytes, json.length, 0, (struct sockaddr *)&dst, sizeof(dst));

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
            if ((ifa->ifa_flags & IFF_BROADCAST) && ifa->ifa_dstaddr && ifa->ifa_dstaddr->sa_family == AF_INET) {
                struct sockaddr_in bdst = *(struct sockaddr_in *)ifa->ifa_dstaddr;
                bdst.sin_port = htons(kBeaconPort);
                (void)sendto(_udpSock, json.bytes, json.length, 0, (struct sockaddr *)&bdst, sizeof(bdst));
            }
        }
        freeifaddrs(ifap);
    }
}

- (void)drainUDPPackets {
    if (_udpSock < 0) return;
    uint8_t buf[1536];
    for (;;) {
        struct sockaddr_in from;
        socklen_t flen = sizeof(from);
        ssize_t n = recvfrom(_udpSock, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &flen);
        if (n <= 0) break;
        buf[n] = 0;
        NSData *d = [NSData dataWithBytes:buf length:(NSUInteger)n];
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *dict = obj;
        if (![dict[@"magic"] isEqualToString:@"L4D2LAN1"]) continue;

        NSString *peerID = [dict[@"id"] isKindOfClass:[NSString class]] ? dict[@"id"] : @"";
        NSString *selfID = [NSString stringWithFormat:@"%llx", (unsigned long long)_hostInstanceID];
        if ([peerID isEqualToString:selfID]) continue;

        char ipBuf[INET_ADDRSTRLEN] = "";
        if (!inet_ntop(AF_INET, &from.sin_addr, ipBuf, sizeof(ipBuf))) continue;
        NSString *ip = [NSString stringWithUTF8String:ipBuf];
        if (is_own_ipv4(ip) && _hosting) continue;

        uint16_t port = (uint16_t)([dict[@"port"] intValue] ?: kDefaultGamePort);
        NSString *key = [NSString stringWithFormat:@"%@:%u", ip, (unsigned)port];
        L4D2LanSession *s = _sessions[key] ?: [L4D2LanSession new];
        s.sessionKey = key;
        s.ipAddress = ip;
        s.port = port;
        s.hostName = [dict[@"host"] isKindOfClass:[NSString class]] ? dict[@"host"] : @"Survivor";
        s.mapName = [dict[@"map"] isKindOfClass:[NSString class]] ? dict[@"map"] : @"c1m1_hotel";
        s.mode = [dict[@"mode"] isKindOfClass:[NSString class]] ? dict[@"mode"] : @"coop";
        s.difficulty = [dict[@"diff"] isKindOfClass:[NSString class]] ? dict[@"diff"] : @"Normal";
        s.players = MAX(1, [dict[@"players"] intValue]);
        s.maxPlayers = MAX(4, [dict[@"max"] intValue]);
        s.lastSeen = CFAbsoluteTimeGetCurrent();
        BOOL isNew = (_sessions[key] == nil);
        _sessions[key] = s;
        if (isNew) [self probeA2SForSession:s];
        [self notifyUpdated];
    }
}

// Quick non-blocking Source Engine A2S_INFO probe to measure live ping & live player count!
- (void)probeA2SForSession:(L4D2LanSession *)session {
    NSString *ip = session.ipAddress;
    uint16_t port = session.port;
    NSString *key = session.sessionKey;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int sock = socket(AF_INET, SOCK_DGRAM, 0);
        if (sock < 0) return;
        struct timeval tv = {0, 350000};
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        dst.sin_port = htons(port);
        if (inet_pton(AF_INET, ip.UTF8String, &dst.sin_addr) != 1) { close(sock); return; }

        static const uint8_t kA2SInfo[] = {
            0xFF, 0xFF, 0xFF, 0xFF, 'T',
            'S','o','u','r','c','e',' ','E','n','g','i','n','e',' ','Q','u','e','r','y', 0x00
        };
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        if (sendto(sock, kA2SInfo, sizeof(kA2SInfo), 0, (struct sockaddr *)&dst, sizeof(dst)) <= 0) {
            close(sock);
            return;
        }
        uint8_t resp[1400];
        ssize_t n = recvfrom(sock, resp, sizeof(resp), 0, NULL, NULL);
        // Handle Source A2S_INFO S2C_CHALLENGE (0x41) response automatically
        if (n >= 9 && resp[0] == 0xFF && resp[1] == 0xFF && resp[2] == 0xFF && resp[3] == 0xFF && resp[4] == 'A') {
            uint8_t retry[sizeof(kA2SInfo) + 4];
            memcpy(retry, kA2SInfo, sizeof(kA2SInfo));
            memcpy(retry + sizeof(kA2SInfo), resp + 5, 4);
            t0 = CFAbsoluteTimeGetCurrent();
            (void)sendto(sock, retry, sizeof(retry), 0, (struct sockaddr *)&dst, sizeof(dst));
            n = recvfrom(sock, resp, sizeof(resp), 0, NULL, NULL);
        }
        CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
        close(sock);
        if (n < 16 || resp[0] != 0xFF || resp[1] != 0xFF || resp[2] != 0xFF || resp[3] != 0xFF || resp[4] != 'I') {
            return;
        }
        int pingMs = MAX(1, (int)llround((t1 - t0) * 1000.0));
        // Parse A2S_INFO: header(5) + proto(1) + name\0 + map\0 + folder\0 + game\0 + appid(2) + players(1) + maxplayers(1)
        size_t pos = 6;
        NSString *parsedMap = nil;
        for (int s = 0; s < 4 && pos < (size_t)n; ++s) {
            size_t start = pos;
            while (pos < (size_t)n && resp[pos] != 0) ++pos;
            if (s == 1 && pos > start) {
                parsedMap = [[NSString alloc] initWithBytes:resp + start length:pos - start encoding:NSUTF8StringEncoding];
            }
            if (pos < (size_t)n) ++pos;
        }
        int players = 1, maxP = 4;
        if (pos + 4 <= (size_t)n) {
            players = resp[pos + 2];
            maxP = resp[pos + 3];
        }
        dispatch_async(self->_netQueue, ^{
            L4D2LanSession *cur = self->_sessions[key];
            if (!cur) return;
            cur.pingMs = pingMs;
            if (players > 0) cur.players = players;
            int modeCap = mode_max_players(cur.mode);
            cur.maxPlayers = (maxP >= 4 && maxP <= modeCap) ? maxP : modeCap;
            if (parsedMap.length) cur.mapName = parsedMap;
            [self notifyUpdated];
        });
    });
}

- (void)periodicTick {
    // Sync live chapter transitions when hosting (e.g. Safe Room transition c1m1 -> c1m2!)
    if (_hosting) {
        char liveLvl[128] = "";
        rt_ios_engine_level(liveLvl, sizeof(liveLvl));
        if (liveLvl[0]) {
            NSString *live = [NSString stringWithUTF8String:liveLvl];
            if (![live isEqualToString:_hostedMap]) {
                _hostedMap = [live copy];
                NSDictionary *txt = [self buildTXTRecord];
                NSData *txtData = [NSNetService dataFromTXTRecordDictionary:txt];
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self->_publishedService setTXTRecordData:txtData];
                });
            }
        }
        [self sendUDPBeacon];
    }

    // Prune timed-out peers
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    NSMutableArray<NSString *> *stale = [NSMutableArray new];
    for (NSString *key in _sessions) {
        if (now - _sessions[key].lastSeen > 8.0) [stale addObject:key];
    }
    if (stale.count) {
        [_sessions removeObjectsForKeys:stale];
        [self notifyUpdated];
    }
}

- (void)startHostingMap:(NSString *)map mode:(NSString *)mode difficulty:(NSString *)difficulty {
    [self startDiscovery];
    NSString *cleanMap = map.length ? map : @"c1m1_hotel";
    NSString *cleanMode = mode.length ? mode : @"coop";
    NSString *cleanDiff = difficulty.length ? difficulty : @"Normal";

    dispatch_async(_netQueue, ^{
        _hosting = YES;
        _hostedMap = [cleanMap copy];
        _hostedMode = [cleanMode copy];
        _hostedDifficulty = [cleanDiff copy];
        _hostedPort = kDefaultGamePort;

        NSString *svcName = [NSString stringWithFormat:@"%s's L4D2", rt_ios_player_name()];
        NSData *txtData = [NSNetService dataFromTXTRecordDictionary:[self buildTXTRecord]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_publishedService stop];
            self->_publishedService = [[NSNetService alloc] initWithDomain:@"local."
                                                                      type:kLanServiceType
                                                                      name:svcName
                                                                      port:(int)self->_hostedPort];
            self->_publishedService.includesPeerToPeer = YES;
            self->_publishedService.delegate = self;
            [self->_publishedService setTXTRecordData:txtData];
            [self->_publishedService publish];
        });

        [self sendUDPBeacon];
        [self notifyUpdated];
    });

    // Configure L4D2 listen server for fast direct LAN connections (sv_allow_lobby_connect_only 0 + LAN rates)
    NSString *cmd = [NSString stringWithFormat:
        @"name \"%s\"; sv_lan 1; sv_allow_lobby_connect_only 0; sv_consistency 0; rate 100000; sv_minrate 30000; sv_maxrate 100000; net_splitpacket_maxrate 100000; net_splitrate 4; mp_gamemode %@; z_difficulty %@; map %@ %@",
        rt_ios_player_name(), cleanMode, cleanDiff, cleanMap, cleanMode];
    fprintf(stderr, "[lan] Host command: %s\n", cmd.UTF8String);
    rt_ios_engine_exec(cmd.UTF8String);
}

- (void)stopHostingAndDisconnect:(BOOL)disconnect {
    dispatch_async(_netQueue, ^{
        _hosting = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->_publishedService stop];
            self->_publishedService = nil;
        });
        [self notifyUpdated];
    });
    if (disconnect) {
        rt_ios_engine_exec("disconnect");
    }
}

- (void)joinAddress:(NSString *)ip port:(uint16_t)port {
    if (!ip.length) return;
    [self stopHostingAndDisconnect:NO];
    uint16_t p = port ? port : kDefaultGamePort;
    NSString *addr = (p == kDefaultGamePort) ? ip : [NSString stringWithFormat:@"%@:%u", ip, (unsigned)p];
    [NSUserDefaults.standardUserDefaults setObject:addr forKey:kLastDirectIPKey];
    NSString *cmd = [NSString stringWithFormat:
        @"name \"%s\"; sv_lan 1; cl_allowdownload 1; rate 100000; net_splitpacket_maxrate 100000; net_splitrate 4; connect %@:%u",
        rt_ios_player_name(), ip, (unsigned)p];
    fprintf(stderr, "[lan] Join command: %s\n", cmd.UTF8String);
    rt_ios_engine_exec(cmd.UTF8String);
}

// ---- NSNetServiceBrowserDelegate & NSNetServiceDelegate ----

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    dispatch_async(_netQueue, ^{
        [self->_resolving addObject:service];
    });
    service.includesPeerToPeer = YES;
    service.delegate = self;
    [service resolveWithTimeout:5.0];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didRemoveService:(NSNetService *)service moreComing:(BOOL)moreComing {
    (void)browser; (void)moreComing;
    dispatch_async(_netQueue, ^{
        [self->_resolving removeObject:service];
    });
}

- (void)netServiceDidResolveAddress:(NSNetService *)sender {
    NSData *txtRaw = sender.TXTRecordData;
    NSDictionary<NSString *, NSData *> *txt = txtRaw ? [NSNetService dictionaryFromTXTRecordData:txtRaw] : @{};
    NSString *(^txtStr)(NSString *, NSString *) = ^NSString *(NSString *k, NSString *fallback) {
        NSData *v = txt[k];
        if (!v.length) return fallback;
        return [[NSString alloc] initWithData:v encoding:NSUTF8StringEncoding] ?: fallback;
    };

    NSString *peerID = txtStr(@"id", @"");
    NSString *selfID = [NSString stringWithFormat:@"%llx", (unsigned long long)_hostInstanceID];
    if ([peerID isEqualToString:selfID]) return;

    NSString *ip = nil;
    for (NSData *addrData in sender.addresses) {
        const struct sockaddr *sa = (const struct sockaddr *)addrData.bytes;
        if (addrData.length >= sizeof(struct sockaddr_in) && sa->sa_family == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
            char buf[INET_ADDRSTRLEN] = "";
            if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                ip = [NSString stringWithUTF8String:buf];
                break;
            }
        }
    }
    if (!ip.length || (is_own_ipv4(ip) && _hosting)) return;

    uint16_t port = (uint16_t)(sender.port > 0 ? sender.port : [txtStr(@"port", @"27015") intValue]);
    if (!port) port = kDefaultGamePort;
    NSString *key = [NSString stringWithFormat:@"%@:%u", ip, (unsigned)port];

    dispatch_async(_netQueue, ^{
        L4D2LanSession *s = self->_sessions[key] ?: [L4D2LanSession new];
        s.sessionKey = key;
        s.ipAddress = ip;
        s.port = port;
        s.hostName = txtStr(@"host", sender.name ?: @"Survivor");
        s.mapName = txtStr(@"map", @"c1m1_hotel");
        s.mode = txtStr(@"mode", @"coop");
        s.difficulty = txtStr(@"diff", @"Normal");
        s.players = MAX(1, s.players);
        s.maxPlayers = MAX(4, [txtStr(@"max", @"4") intValue]);
        s.fromBonjour = YES;
        s.lastSeen = CFAbsoluteTimeGetCurrent();
        self->_sessions[key] = s;
        [self probeA2SForSession:s];
        [self notifyUpdated];
    });
}

@end

// ---- Native iOS Liquid Glass Local Multiplayer (Squad) Sheet ----

@interface L4D2SquadSheetVC : UIViewController <UITextFieldDelegate, UIAdaptivePresentationControllerDelegate>
@end

@implementation L4D2SquadSheetVC {
    UISegmentedControl *_tabSeg;
    UITextField *_nameField;
    UILabel *_ipBadgeLbl;

    // Tab 0: Nearby
    UIView *_nearbyPane;
    UIStackView *_nearbyListStack;
    UILabel *_nearbyEmptyLbl;

    // Tab 1: Host
    UIView *_hostPane;
    UIButton *_campaignBtn;
    UIButton *_chapterBtn;
    UISegmentedControl *_modeSeg;
    UISegmentedControl *_diffSeg;
    UIButton *_hostStartBtn;
    UIView *_activeHostCard;
    UILabel *_activeHostTitleLbl;
    UILabel *_activeHostMetaLbl;
    UIImageView *_hostQRView;
    int _selCampaign;
    int _selChapter;

    // Tab 2: Direct IP
    UIView *_directPane;
    UITextField *_ipField;
    UIButton *_connectBtn;
}

static UIColor *l4d2_crimson(void) { return [UIColor colorWithRed:0.86 green:0.17 blue:0.17 alpha:1.0]; }
static UIColor *l4d2_green(void)   { return [UIColor colorWithRed:0.15 green:0.78 blue:0.42 alpha:1.0]; }

static UIButton *make_squad_btn(NSString *title, NSString *_Nullable sym, BOOL prominent, UIColor *tint, id target, SEL action) {
    UIButtonConfiguration *cfg = nil;
#if __has_include(<UIKit/UIGlassEffect.h>)
    if (@available(iOS 26.0, *)) {
        cfg = prominent ? [UIButtonConfiguration prominentGlassButtonConfiguration]
                        : [UIButtonConfiguration glassButtonConfiguration];
    }
#endif
    if (!cfg) {
        cfg = prominent ? [UIButtonConfiguration filledButtonConfiguration]
                        : [UIButtonConfiguration tintedButtonConfiguration];
    }
    cfg.title = title;
    cfg.baseBackgroundColor = tint;
    cfg.baseForegroundColor = prominent ? UIColor.whiteColor : tint;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(11, 16, 11, 16);
    if (sym.length) {
        cfg.image = [UIImage systemImageNamed:sym];
        cfg.imagePadding = 6;
    }
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

static UIView *make_card(void) {
    UIView *v = [UIView new];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.065];
    v.layer.cornerRadius = 16;
    v.layer.cornerCurve = kCACornerCurveContinuous;
    v.layer.borderWidth = 1.0;
    v.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
    return v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Local Multiplayer";
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.065 blue:0.075 alpha:1.0];
    self.view.tintColor = l4d2_crimson();
    // Place Close on the left so it never collides with iPhone Duo's top-right camera cutout.
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Close"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(closeTapped)];
    self.navigationItem.leftBarButtonItem.tintColor = [UIColor colorWithWhite:0.92 alpha:0.95];

    [[L4D2LanManager shared] startDiscovery];

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    [self.view addSubview:scroll];

    UIStackView *root = [UIStackView new];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 14;
    [scroll addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [root.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:14],
        [root.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16],
        [root.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [root.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-22],
        [root.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32],
    ]];

    // 1. Survivor Identity Card (Nickname + LAN IP)
    UIView *idCard = make_card();
    UIStackView *idStack = [UIStackView new];
    idStack.translatesAutoresizingMaskIntoConstraints = NO;
    idStack.axis = UILayoutConstraintAxisVertical;
    idStack.spacing = 8;
    [idCard addSubview:idStack];
    [NSLayoutConstraint activateConstraints:@[
        [idStack.topAnchor constraintEqualToAnchor:idCard.topAnchor constant:12],
        [idStack.leadingAnchor constraintEqualToAnchor:idCard.leadingAnchor constant:14],
        [idStack.trailingAnchor constraintEqualToAnchor:idCard.trailingAnchor constant:-14],
        [idStack.bottomAnchor constraintEqualToAnchor:idCard.bottomAnchor constant:-12],
    ]];

    UILabel *idHdr = [UILabel new];
    idHdr.text = @"SURVIVOR PROFILE";
    idHdr.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    idHdr.textColor = [UIColor colorWithWhite:1.0 alpha:0.50];

    _ipBadgeLbl = [UILabel new];
    NSString *myIP = local_ipv4_address();
    _ipBadgeLbl.text = myIP.length ? [NSString stringWithFormat:@"Wi-Fi %@", myIP] : @"Peer-to-Peer Ready";
    _ipBadgeLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold];
    _ipBadgeLbl.textColor = l4d2_green();
    _ipBadgeLbl.textAlignment = NSTextAlignmentRight;

    UIStackView *idTop = [[UIStackView alloc] initWithArrangedSubviews:@[idHdr, _ipBadgeLbl]];
    idTop.axis = UILayoutConstraintAxisHorizontal;
    [idStack addArrangedSubview:idTop];

    _nameField = [UITextField new];
    _nameField.text = [NSString stringWithUTF8String:rt_ios_player_name()];
    _nameField.placeholder = @"Your survivor nickname";
    _nameField.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _nameField.textColor = UIColor.whiteColor;
    _nameField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
    _nameField.layer.cornerRadius = 10;
    _nameField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 38)];
    _nameField.leftViewMode = UITextFieldViewModeAlways;
    _nameField.returnKeyType = UIReturnKeyDone;
    _nameField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _nameField.delegate = self;
    [_nameField.heightAnchor constraintEqualToConstant:38].active = YES;
    [idStack addArrangedSubview:_nameField];
    [root addArrangedSubview:idCard];

    // 2. Mode Switcher (Nearby / Host / Direct IP)
    _tabSeg = [[UISegmentedControl alloc] initWithItems:@[@"Join Nearby", @"Host Game", @"Direct IP"]];
    _tabSeg.selectedSegmentIndex = [L4D2LanManager shared].hosting ? 1 : 0;
    [_tabSeg addTarget:self action:@selector(tabChanged:) forControlEvents:UIControlEventValueChanged];
    [root addArrangedSubview:_tabSeg];

    // 3. Nearby Pane
    _nearbyPane = [UIView new];
    UIStackView *nStack = [UIStackView new];
    nStack.translatesAutoresizingMaskIntoConstraints = NO;
    nStack.axis = UILayoutConstraintAxisVertical;
    nStack.spacing = 10;
    [_nearbyPane addSubview:nStack];
    [NSLayoutConstraint activateConstraints:@[
        [nStack.topAnchor constraintEqualToAnchor:_nearbyPane.topAnchor],
        [nStack.leadingAnchor constraintEqualToAnchor:_nearbyPane.leadingAnchor],
        [nStack.trailingAnchor constraintEqualToAnchor:_nearbyPane.trailingAnchor],
        [nStack.bottomAnchor constraintEqualToAnchor:_nearbyPane.bottomAnchor],
    ]];

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spin.color = l4d2_green();
    [spin startAnimating];
    UILabel *scanLbl = [UILabel new];
    scanLbl.text = @"Scanning nearby friends on Wi-Fi & Peer-to-Peer...";
    scanLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    scanLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    UIStackView *scanRow = [[UIStackView alloc] initWithArrangedSubviews:@[spin, scanLbl]];
    scanRow.axis = UILayoutConstraintAxisHorizontal;
    scanRow.spacing = 8;
    [nStack addArrangedSubview:scanRow];

    _nearbyListStack = [UIStackView new];
    _nearbyListStack.axis = UILayoutConstraintAxisVertical;
    _nearbyListStack.spacing = 10;
    [nStack addArrangedSubview:_nearbyListStack];

    _nearbyEmptyLbl = [UILabel new];
    _nearbyEmptyLbl.text = @"No nearby Left 4 Dead 2 hosts found yet.\nHave a friend tap Host Game on the same Wi-Fi or Hotspot, or tap Host Game to start a squad right here.";
    _nearbyEmptyLbl.font = [UIFont systemFontOfSize:13];
    _nearbyEmptyLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _nearbyEmptyLbl.numberOfLines = 0;
    _nearbyEmptyLbl.textAlignment = NSTextAlignmentCenter;
    [nStack addArrangedSubview:_nearbyEmptyLbl];
    [root addArrangedSubview:_nearbyPane];

    // 4. Host Pane
    _hostPane = [UIView new];
    UIStackView *hStack = [UIStackView new];
    hStack.translatesAutoresizingMaskIntoConstraints = NO;
    hStack.axis = UILayoutConstraintAxisVertical;
    hStack.spacing = 12;
    [_hostPane addSubview:hStack];
    [NSLayoutConstraint activateConstraints:@[
        [hStack.topAnchor constraintEqualToAnchor:_hostPane.topAnchor],
        [hStack.leadingAnchor constraintEqualToAnchor:_hostPane.leadingAnchor],
        [hStack.trailingAnchor constraintEqualToAnchor:_hostPane.trailingAnchor],
        [hStack.bottomAnchor constraintEqualToAnchor:_hostPane.bottomAnchor],
    ]];

    // Active Host Live Card (visible while hosting)
    _activeHostCard = make_card();
    _activeHostCard.layer.borderColor = [l4d2_green() colorWithAlphaComponent:0.55].CGColor;
    UIStackView *ahStack = [UIStackView new];
    ahStack.translatesAutoresizingMaskIntoConstraints = NO;
    ahStack.axis = UILayoutConstraintAxisVertical;
    ahStack.spacing = 8;
    [_activeHostCard addSubview:ahStack];
    [NSLayoutConstraint activateConstraints:@[
        [ahStack.topAnchor constraintEqualToAnchor:_activeHostCard.topAnchor constant:12],
        [ahStack.leadingAnchor constraintEqualToAnchor:_activeHostCard.leadingAnchor constant:14],
        [ahStack.trailingAnchor constraintEqualToAnchor:_activeHostCard.trailingAnchor constant:-14],
        [ahStack.bottomAnchor constraintEqualToAnchor:_activeHostCard.bottomAnchor constant:-12],
    ]];
    _activeHostTitleLbl = [UILabel new];
    _activeHostTitleLbl.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    _activeHostTitleLbl.textColor = l4d2_green();
    _activeHostMetaLbl = [UILabel new];
    _activeHostMetaLbl.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightMedium];
    _activeHostMetaLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    _activeHostMetaLbl.numberOfLines = 0;

    _hostQRView = [UIImageView new];
    _hostQRView.contentMode = UIViewContentModeScaleAspectFit;
    _hostQRView.backgroundColor = UIColor.whiteColor;
    _hostQRView.layer.cornerRadius = 10;
    _hostQRView.clipsToBounds = YES;
    _hostQRView.translatesAutoresizingMaskIntoConstraints = NO;
    [_hostQRView.widthAnchor constraintEqualToConstant:92].active = YES;
    [_hostQRView.heightAnchor constraintEqualToConstant:92].active = YES;

    UIStackView *ahText = [[UIStackView alloc] initWithArrangedSubviews:@[_activeHostTitleLbl, _activeHostMetaLbl]];
    ahText.axis = UILayoutConstraintAxisVertical;
    ahText.spacing = 4;
    UIStackView *ahRow = [[UIStackView alloc] initWithArrangedSubviews:@[ahText, _hostQRView]];
    ahRow.axis = UILayoutConstraintAxisHorizontal;
    ahRow.alignment = UIStackViewAlignmentCenter;
    ahRow.spacing = 12;
    [ahStack addArrangedSubview:ahRow];

    UIButton *stopBtn = make_squad_btn(@"Stop Hosting", @"stop.circle.fill", NO, UIColor.systemRedColor, self, @selector(stopHostingTapped));
    [ahStack addArrangedSubview:stopBtn];
    [hStack addArrangedSubview:_activeHostCard];

    // Campaign + Chapter Picker Card
    UIView *cfgCard = make_card();
    UIStackView *cStack = [UIStackView new];
    cStack.translatesAutoresizingMaskIntoConstraints = NO;
    cStack.axis = UILayoutConstraintAxisVertical;
    cStack.spacing = 10;
    [cfgCard addSubview:cStack];
    [NSLayoutConstraint activateConstraints:@[
        [cStack.topAnchor constraintEqualToAnchor:cfgCard.topAnchor constant:12],
        [cStack.leadingAnchor constraintEqualToAnchor:cfgCard.leadingAnchor constant:14],
        [cStack.trailingAnchor constraintEqualToAnchor:cfgCard.trailingAnchor constant:-14],
        [cStack.bottomAnchor constraintEqualToAnchor:cfgCard.bottomAnchor constant:-12],
    ]];

    _campaignBtn = make_squad_btn(@"", @"map.fill", NO, UIColor.whiteColor, self, @selector(noop));
    _campaignBtn.showsMenuAsPrimaryAction = YES;
    _chapterBtn = make_squad_btn(@"", @"flag.fill", NO, UIColor.whiteColor, self, @selector(noop));
    _chapterBtn.showsMenuAsPrimaryAction = YES;
    [cStack addArrangedSubview:_campaignBtn];
    [cStack addArrangedSubview:_chapterBtn];

    _modeSeg = [[UISegmentedControl alloc] initWithItems:@[@"Co-op", @"Realism", @"Versus", @"Survival"]];
    _modeSeg.selectedSegmentIndex = 0;
    [cStack addArrangedSubview:_modeSeg];

    _diffSeg = [[UISegmentedControl alloc] initWithItems:@[@"Easy", @"Normal", @"Advanced", @"Expert"]];
    _diffSeg.selectedSegmentIndex = 1;
    [cStack addArrangedSubview:_diffSeg];

    _hostStartBtn = make_squad_btn(@"Start Local Server", @"antenna.radiowaves.left.and.right", YES, l4d2_crimson(), self, @selector(startHostTapped));
    [cStack addArrangedSubview:_hostStartBtn];
    [hStack addArrangedSubview:cfgCard];
    [root addArrangedSubview:_hostPane];

    // 5. Direct IP Pane
    _directPane = [UIView new];
    UIView *dCard = make_card();
    UIStackView *dStack = [UIStackView new];
    dStack.translatesAutoresizingMaskIntoConstraints = NO;
    dStack.axis = UILayoutConstraintAxisVertical;
    dStack.spacing = 12;
    [dCard addSubview:dStack];
    [_directPane addSubview:dCard];
    [NSLayoutConstraint activateConstraints:@[
        [dCard.topAnchor constraintEqualToAnchor:_directPane.topAnchor],
        [dCard.leadingAnchor constraintEqualToAnchor:_directPane.leadingAnchor],
        [dCard.trailingAnchor constraintEqualToAnchor:_directPane.trailingAnchor],
        [dCard.bottomAnchor constraintEqualToAnchor:_directPane.bottomAnchor],
        [dStack.topAnchor constraintEqualToAnchor:dCard.topAnchor constant:14],
        [dStack.leadingAnchor constraintEqualToAnchor:dCard.leadingAnchor constant:14],
        [dStack.trailingAnchor constraintEqualToAnchor:dCard.trailingAnchor constant:-14],
        [dStack.bottomAnchor constraintEqualToAnchor:dCard.bottomAnchor constant:-14],
    ]];

    UILabel *dHelp = [UILabel new];
    dHelp.text = @"Enter a friend's LAN IP address (e.g. 192.168.1.42 or 192.168.1.42:27015) to join directly over Wi-Fi, Hotspot, or Mac ↔ iPhone.";
    dHelp.font = [UIFont systemFontOfSize:13];
    dHelp.textColor = [UIColor colorWithWhite:1.0 alpha:0.68];
    dHelp.numberOfLines = 0;
    [dStack addArrangedSubview:dHelp];

    _ipField = [UITextField new];
    _ipField.placeholder = @"192.168.1.42:27015";
    _ipField.text = [NSUserDefaults.standardUserDefaults stringForKey:kLastDirectIPKey] ?: @"";
    _ipField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    _ipField.autocorrectionType = UITextAutocorrectionTypeNo;
    _ipField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _ipField.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightSemibold];
    _ipField.textColor = UIColor.whiteColor;
    _ipField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.07];
    _ipField.layer.cornerRadius = 10;
    _ipField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 42)];
    _ipField.leftViewMode = UITextFieldViewModeAlways;
    _ipField.returnKeyType = UIReturnKeyGo;
    _ipField.delegate = self;
    [_ipField.heightAnchor constraintEqualToConstant:42].active = YES;
    [dStack addArrangedSubview:_ipField];

    _connectBtn = make_squad_btn(@"Connect to Server", @"bolt.horizontal.fill", YES, l4d2_crimson(), self, @selector(directConnectTapped));
    [dStack addArrangedSubview:_connectBtn];
    [root addArrangedSubview:_directPane];

    [self rebuildCampaignMenus];
    [self syncTabs];
    [self reloadSessions];
    [self syncHostBanner];

    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(onLanUpdated)
                                               name:kLanUpdatedNote
                                             object:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)noop {}

- (void)rebuildCampaignMenus {
    __weak typeof(self) weakSelf = self;
    NSMutableArray<UIAction *> *campActions = [NSMutableArray new];
    for (int i = 0; i < kCampaignCount; ++i) {
        NSString *title = [NSString stringWithFormat:@"%s (%s)", kCampaigns[i].name, kCampaigns[i].tag];
        UIAction *a = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction *act) {
            (void)act;
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_selCampaign = i;
            s->_selChapter = 0;
            [s rebuildCampaignMenus];
        }];
        if (i == _selCampaign) a.state = UIMenuElementStateOn;
        [campActions addObject:a];
    }
    _campaignBtn.menu = [UIMenu menuWithTitle:@"Campaign" children:campActions];
    UIButtonConfiguration *ccfg = _campaignBtn.configuration;
    ccfg.title = [NSString stringWithFormat:@"Campaign: %s", kCampaigns[_selCampaign].name];
    _campaignBtn.configuration = ccfg;

    NSMutableArray<UIAction *> *chapActions = [NSMutableArray new];
    const L4D2Campaign *c = &kCampaigns[_selCampaign];
    for (int j = 0; j < c->count; ++j) {
        NSString *title = [NSString stringWithUTF8String:c->chapters[j].title];
        UIAction *a = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction *act) {
            (void)act;
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_selChapter = j;
            [s rebuildCampaignMenus];
        }];
        if (j == _selChapter) a.state = UIMenuElementStateOn;
        [chapActions addObject:a];
    }
    _chapterBtn.menu = [UIMenu menuWithTitle:@"Chapter" children:chapActions];
    UIButtonConfiguration *chcfg = _chapterBtn.configuration;
    chcfg.title = [NSString stringWithFormat:@"Chapter: %s", c->chapters[_selChapter].title];
    _chapterBtn.configuration = chcfg;
}

- (void)syncTabs {
    NSInteger idx = _tabSeg.selectedSegmentIndex;
    _nearbyPane.hidden = (idx != 0);
    _hostPane.hidden   = (idx != 1);
    _directPane.hidden = (idx != 2);
}

- (void)syncHostBanner {
    L4D2LanManager *mgr = [L4D2LanManager shared];
    _activeHostCard.hidden = !mgr.hosting;
    if (!mgr.hosting) return;
    NSString *ip = local_ipv4_address();
    _activeHostTitleLbl.text = @"● LIVE LOCAL SERVER";
    _activeHostMetaLbl.text = [NSString stringWithFormat:@"%@\n%@ · %@\nAddress: %@:%u",
                               campaign_label_for_map(mgr.hostedMap),
                               mgr.hostedMode.uppercaseString,
                               mgr.hostedDifficulty,
                               ip.length ? ip : @"Local Wi-Fi",
                               (unsigned)mgr.hostedPort];
    if (ip.length) {
        _hostQRView.hidden = NO;
        _hostQRView.image = make_lan_qr_image([NSString stringWithFormat:@"l4d2lan://%@:%u", ip, (unsigned)mgr.hostedPort], 180);
    } else {
        _hostQRView.hidden = YES;
    }
    UIButtonConfiguration *cfg = _hostStartBtn.configuration;
    cfg.title = @"Switch Campaign / Restart Server";
    _hostStartBtn.configuration = cfg;
}

- (void)reloadSessions {
    for (UIView *v in [_nearbyListStack.arrangedSubviews copy]) {
        [_nearbyListStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    NSArray<L4D2LanSession *> *list = [[L4D2LanManager shared] sessionsSnapshot];
    _nearbyEmptyLbl.hidden = (list.count > 0);

    for (L4D2LanSession *s in list) {
        UIView *card = make_card();
        UIStackView *row = [UIStackView new];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 12;
        [card addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
            [row.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14],
            [row.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        ]];

        UILabel *hostLbl = [UILabel new];
        hostLbl.text = [NSString stringWithFormat:@"● %@", s.hostName];
        hostLbl.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        hostLbl.textColor = UIColor.whiteColor;

        UILabel *mapLbl = [UILabel new];
        mapLbl.text = campaign_label_for_map(s.mapName);
        mapLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        mapLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.82];

        NSString *pingTxt = s.pingMs > 0 ? [NSString stringWithFormat:@" · %d ms", s.pingMs] : @"";
        int cap = mode_max_players(s.mode);
        int displayMax = (s.maxPlayers >= 4 && s.maxPlayers <= cap) ? s.maxPlayers : cap;
        int displayPlayers = MIN(MAX(1, s.players), displayMax);
        UILabel *metaLbl = [UILabel new];
        metaLbl.text = [NSString stringWithFormat:@"%@ · %@ · %d/%d%@\n%@",
                        s.mode.uppercaseString, s.difficulty, displayPlayers, displayMax, pingTxt, s.ipAddress];
        metaLbl.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
        metaLbl.textColor = l4d2_green();
        metaLbl.numberOfLines = 2;

        UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[hostLbl, mapLbl, metaLbl]];
        info.axis = UILayoutConstraintAxisVertical;
        info.spacing = 3;
        [row addArrangedSubview:info];

        __weak typeof(self) weakSelf = self;
        UIButton *joinBtn = make_squad_btn(@"Join", nil, YES, l4d2_crimson(), self, @selector(noop));
        [joinBtn setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [joinBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *act) {
            (void)act;
            [weakSelf commitPlayerName];
            p2_haptics_click(0.6f);
            [[L4D2LanManager shared] joinAddress:s.ipAddress port:s.port];
            [weakSelf closeTapped];
        }] forControlEvents:UIControlEventTouchUpInside];
        [row addArrangedSubview:joinBtn];

        [_nearbyListStack addArrangedSubview:card];
    }
}

- (void)onLanUpdated {
    [self reloadSessions];
    [self syncHostBanner];
}

- (void)commitPlayerName {
    NSString *txt = [_nameField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (txt.length) {
        rt_ios_set_player_name(txt.UTF8String);
    }
}

- (void)tabChanged:(UISegmentedControl *)seg {
    (void)seg;
    p2_haptics_click(0.35f);
    [self.view endEditing:YES];
    [self syncTabs];
}

- (void)startHostTapped {
    [self commitPlayerName];
    p2_haptics_click(0.65f);
    static const char *const kModes[] = {"coop", "realism", "versus", "survival"};
    static const char *const kDiffs[] = {"Easy", "Normal", "Hard", "Impossible"};
    int mi = (int)MAX(0, MIN(3, _modeSeg.selectedSegmentIndex));
    int di = (int)MAX(0, MIN(3, _diffSeg.selectedSegmentIndex));
    const char *map = kCampaigns[_selCampaign].chapters[_selChapter].map;
    [[L4D2LanManager shared] startHostingMap:[NSString stringWithUTF8String:map]
                                        mode:[NSString stringWithUTF8String:kModes[mi]]
                                  difficulty:[NSString stringWithUTF8String:kDiffs[di]]];
    [self syncHostBanner];
    [self closeTapped];
}

- (void)stopHostingTapped {
    p2_haptics_click(0.45f);
    [[L4D2LanManager shared] stopHostingAndDisconnect:YES];
    [self syncHostBanner];
}

- (void)directConnectTapped {
    [self commitPlayerName];
    NSString *raw = [_ipField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!raw.length) return;
    if ([raw hasPrefix:@"l4d2lan://"]) raw = [raw substringFromIndex:10];
    NSString *ip = raw;
    uint16_t port = kDefaultGamePort;
    NSRange colon = [raw rangeOfString:@":"];
    if (colon.location != NSNotFound) {
        ip = [raw substringToIndex:colon.location];
        int p = [[raw substringFromIndex:colon.location + 1] intValue];
        if (p > 0 && p <= 65535) port = (uint16_t)p;
    }
    p2_haptics_click(0.6f);
    [[L4D2LanManager shared] joinAddress:ip port:port];
    [self closeTapped];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    if (textField == _nameField) {
        [self commitPlayerName];
    } else if (textField == _ipField) {
        [self directConnectTapped];
    }
    return YES;
}

- (void)closeTapped {
    [self commitPlayerName];
    [self dismissViewControllerAnimated:YES completion:^{
        p2_controls_set_settings_open(NO);
    }];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)controller {
    (void)controller;
    [self commitPlayerName];
    p2_controls_set_settings_open(NO);
}

@end

@interface L4D2SquadNavController : UINavigationController
@end
@implementation L4D2SquadNavController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if (self.presentingViewController) return self.presentingViewController.supportedInterfaceOrientations;
    return UIInterfaceOrientationMaskAllButUpsideDown;
}
@end

// ---- C Bridge ----

void l4d2_lan_start_background_discovery(void) {
    [[L4D2LanManager shared] startDiscovery];
}

int l4d2_lan_nearby_count(void) {
    return [[L4D2LanManager shared] nearbyCount];
}

int l4d2_lan_is_hosting(void) {
    return [L4D2LanManager shared].hosting ? 1 : 0;
}

void l4d2_lan_quick_solo_dead_center(void) {
    NSString *cmd = [NSString stringWithFormat:
        @"name \"%s\"; sv_lan 1; sv_allow_lobby_connect_only 0; sv_consistency 0; z_difficulty Normal; map c1m1_hotel coop",
        rt_ios_player_name()];
    rt_ios_engine_exec(cmd.UTF8String);
}

void l4d2_lan_disconnect(void) {
    [[L4D2LanManager shared] stopHostingAndDisconnect:YES];
}

void l4d2_lan_present(UIViewController *presenter) {
    if (!presenter || !presenter.view.window || presenter.presentedViewController) return;
    L4D2SquadSheetVC *vc = [L4D2SquadSheetVC new];
    L4D2SquadNavController *nav = [[L4D2SquadNavController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.navigationBar.prefersLargeTitles = NO;
    UINavigationBarAppearance *barApp = [UINavigationBarAppearance new];
    [barApp configureWithOpaqueBackground];
    barApp.backgroundColor = [UIColor colorWithRed:0.06 green:0.065 blue:0.075 alpha:1.0];
    barApp.titleTextAttributes = @{NSForegroundColorAttributeName: UIColor.whiteColor};
    barApp.shadowColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    nav.navigationBar.standardAppearance = barApp;
    nav.navigationBar.scrollEdgeAppearance = barApp;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.preferredContentSize = CGSizeMake(460.0, 580.0);
    if (nav.sheetPresentationController) {
        nav.sheetPresentationController.detents = @[
            UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent,
        ];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
        nav.sheetPresentationController.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
    }
    nav.presentationController.delegate = vc;
    p2_controls_set_settings_open(YES);
    [presenter presentViewController:nav animated:YES completion:nil];
}

#endif
