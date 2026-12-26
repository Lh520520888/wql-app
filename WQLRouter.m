#import "WQLRouter.h"
#import <dispatch/dispatch.h>
#import "Hotd0gShim.h"
#import "WQLBuildInfo.h"
#import "WQLHotdogCarrier.h"
#import "WQLHotdogToken.h"
#import "WQLHotdogXPC.h"
#import "WQLLog.h"

typedef struct {
    NSUInteger attempts;
    NSUInteger ok;
    double totalSec;
    CFAbsoluteTime lastFail;
} WQLChanStat;

static WQLChanStat gStat[5];
static BOOL gPreflightDone = NO;
static CFAbsoluteTime gPreflightAt = 0;
static BOOL gShimOK = NO;
static BOOL gCarrierOK = NO;
static BOOL gXpcOK = NO;
static double gShimMs = 0;
static double gCarrierMs = 0;
static NSRecursiveLock *gLock = nil;

static void wqr_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLock = [NSRecursiveLock new]; });
}

static double wqr_score(WQLChannel ch, double fallbackMs)
{
    wqr_init();
    [gLock lock];
    WQLChanStat s = gStat[ch];
    [gLock unlock];

    double avgMs = s.attempts ? (s.totalSec / (double)s.attempts) * 1000.0 : fallbackMs;
    if (avgMs <= 0) avgMs = 20.0;
    double rate = (double)(s.ok + 1) / (double)(s.attempts + 2);   // 拉普拉斯平滑
    double score = rate * 1000.0 / (avgMs + 5.0);
    if (s.lastFail > 0 && CFAbsoluteTimeGetCurrent() - s.lastFail < 30.0) score *= 0.1;
    return score;
}

@implementation WQLRouter

+ (void)preflightIfNeeded
{
    wqr_init();
    [gLock lock];
    BOOL fresh = gPreflightDone && (CFAbsoluteTimeGetCurrent() - gPreflightAt < 300.0);
    [gLock unlock];
    if (fresh) return;
    [self preflightForce];
}

+ (void)preflightForce
{
    wqr_init();
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();

    // 1) shim：直接打一次真往返（绕开 Token 的 60s 缓存），测出真实耗时
    static dispatch_once_t loggerOnce;
    dispatch_once(&loggerOnce, ^{
        hd_set_logger(^(NSString *line) { WQLLogLine(@"[hotd0g] %@", line); });
    });
    CFAbsoluteTime a = CFAbsoluteTimeGetCurrent();
    NSDictionary *shimR = hd_photos_grant(@"/private/var/mobile/Containers/Data/Application");
    double shimMs = (CFAbsoluteTimeGetCurrent() - a) * 1000.0;
    BOOL shim = [shimR[@"ok"] boolValue];

    // 2) 自研 carrier：书签里已经有 0x2070 的机器才拿得到（300s 节流，这里多是缓存命中）
    a = CFAbsoluteTimeGetCurrent();
    BOOL carrier = [WQLHotdogCarrier ensureWithBM:NULL blob:NULL];
    double carrierMs = (CFAbsoluteTimeGetCurrent() - a) * 1000.0;

    // 3) XPC（siriactionsd 是否回包）
    NSTimeInterval probeSec = 0;
    NSString *xdetail = nil;
    WQLHDServiceState st = [WQLHotdogXPC probeServiceWithSeconds:&probeSec detail:&xdetail];
    BOOL xpc = (st == WQLHDServiceAnswering);

    // 4) worse_query：版本级判定（<26 不存在；27.3b2+ 已修）
    BOOL wqVersionOK = [WQLBuildInfo worseQueryOSSupported];

    [gLock lock];
    gShimOK = shim;
    gCarrierOK = carrier;
    gXpcOK = xpc;
    gShimMs = shimMs;
    gCarrierMs = carrierMs;
    gPreflightDone = YES;
    gPreflightAt = CFAbsoluteTimeGetCurrent();
    NSUInteger wqTries = gStat[WQLChannelWorseQuery].attempts;
    NSUInteger wqOks = gStat[WQLChannelWorseQuery].ok;
    [gLock unlock];

    double hdScore = wqr_score(WQLChannelHDPhotos, shim && shimMs > 0 ? shimMs : 40.0);
    double wqScore = wqr_score(WQLChannelWorseQuery, 30.0);
    NSString *first = [self hotdogFirst] ? @"hotd0g" : @"wq";

    WQLLogLine(@"[router] 预检 %.0fms：wq=%@(%lu/%lu) · shim=%@(%.0fms) · carrier=%@(%.0fms 缓存) · xpc=%@（%@）",
               (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
               wqVersionOK ? ([self wqUsable] ? @"可用" : @"实测不可用") : @"版本不支持",
               (unsigned long)wqOks, (unsigned long)wqTries,
               shim ? @"可用" : @"不可用", shimMs,
               carrier ? @"有" : @"无", carrierMs,
               xpc ? @"可达" : @"不可达",
               xdetail.length ? xdetail : @"-");
    WQLLogLine(@"[router] 决策：hotd0g 得分 %.1f（%.0fms）vs wq 得分 %.1f（%lu 次实测）→ 先上=%@",
               hdScore, shimMs > 0 ? shimMs : 40.0, wqScore,
               (unsigned long)wqTries, first);
}

+ (BOOL)wqUsable
{
    // 版本级：<26 不存在，27.3b2+ 已被苹果修
    if (![WQLBuildInfo worseQueryOSSupported]) return NO;

    // 实测级：连试 2 次一次都没成 → 本机这条路就是不通，交给 hotd0g
    wqr_init();
    [gLock lock];
    NSUInteger a = gStat[WQLChannelWorseQuery].attempts;
    NSUInteger ok = gStat[WQLChannelWorseQuery].ok;
    [gLock unlock];
    if (a >= 2 && ok == 0) return NO;

    return YES;
}

+ (BOOL)shimUsable
{
    wqr_init();
    [gLock lock];
    BOOL v = gShimOK;
    [gLock unlock];
    return v;
}

+ (BOOL)carrierUsable
{
    wqr_init();
    [gLock lock];
    BOOL v = gCarrierOK;
    [gLock unlock];
    return v;
}

+ (BOOL)hotdogUsable
{
    if ([self shimUsable] || [self carrierUsable]) return YES;
    return [WQLHotdogToken shimAvailable];     // 预检过期时现测一次
}

+ (BOOL)hotdogFirst
{
    wqr_init();
    if (![self hotdogUsable]) return NO;
    if (![self wqUsable]) return YES;          // wq 根本不能用（<26 / 27.3b2+）→ 先 hotd0g

    [gLock lock];
    double shimMs = gShimMs;
    [gLock unlock];

    double hd = wqr_score(WQLChannelHDPhotos,
                          ([self shimUsable] && shimMs > 0) ? shimMs : 40.0);
    double wq = wqr_score(WQLChannelWorseQuery, 30.0);
    return hd > wq * 1.15;
}

+ (int64_t)acquireHotdogForPath:(NSString *)path detail:(NSString **)detail
{
    if (!path.length) return WQLHDStatusNoToken;

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    NSString *d = nil;
    int64_t h = [WQLHotdogToken tokenForPath:path detail:&d];
    double sec = CFAbsoluteTimeGetCurrent() - t0;

    [self noteChannel:WQLChannelHDPhotos ok:(h > 0) seconds:sec];
    if (detail) *detail = d;

    WQLLogLine(@"[router] hotd0g %@ → %@（%.0fms）%@",
               path.lastPathComponent ?: path,
               h > 0 ? @"成功" : @"失败",
               sec * 1000.0,
               h > 0 ? @"" : [NSString stringWithFormat:@"：%@", d ?: @"-"]);
    return h;
}

+ (void)noteChannel:(WQLChannel)ch ok:(BOOL)ok seconds:(double)sec
{
    if (ch <= WQLChannelNone || ch > WQLChannelHDPlain) return;
    wqr_init();
    [gLock lock];
    gStat[ch].attempts += 1;
    if (ok) gStat[ch].ok += 1;
    else gStat[ch].lastFail = CFAbsoluteTimeGetCurrent();
    if (sec > 0 && sec < 600) gStat[ch].totalSec += sec;
    [gLock unlock];
}

+ (NSString *)report
{
    wqr_init();
    [gLock lock];
    BOOL shim = gShimOK, carrier = gCarrierOK, xpc = gXpcOK;
    double shimMs = gShimMs, carrierMs = gCarrierMs;
    NSUInteger wqA = gStat[WQLChannelWorseQuery].attempts, wqO = gStat[WQLChannelWorseQuery].ok;
    NSUInteger hdA = gStat[WQLChannelHDPhotos].attempts, hdO = gStat[WQLChannelHDPhotos].ok;
    [gLock unlock];

    return [NSString stringWithFormat:
            @"router：wq=%@(%lu/%lu) · shim=%@(%.0fms) · carrier=%@(%.0fms) · xpc=%@ | 先上=%@",
            [self wqUsable] ? @"可用" : @"不可用", (unsigned long)wqO, (unsigned long)wqA,
            shim ? @"可用" : @"不可用", shimMs,
            carrier ? @"有" : @"无", carrierMs,
            xpc ? @"可达" : @"不可达",
            [self hotdogFirst] ? @"hotd0g" : @"wq"];
}

+ (NSDictionary<NSString *, id> *)snapshot
{
    wqr_init();
    [gLock lock];
    NSDictionary *d = @{
        @"preflightDone": @(gPreflightDone),
        @"shim": @(gShimOK),
        @"carrier": @(gCarrierOK),
        @"xpc": @(gXpcOK),
        @"shimMs": @(gShimMs),
        @"carrierMs": @(gCarrierMs),
        @"wqAttempts": @(gStat[WQLChannelWorseQuery].attempts),
        @"wqOks": @(gStat[WQLChannelWorseQuery].ok),
        @"hdAttempts": @(gStat[WQLChannelHDPhotos].attempts),
        @"hdOks": @(gStat[WQLChannelHDPhotos].ok),
    };
    [gLock unlock];
    return d;
}

@end