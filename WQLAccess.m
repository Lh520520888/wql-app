#import "WQLAccess.h"
#import <dispatch/dispatch.h>
#import "WQLEscape.h"
#import "WQLLog.h"
#import "WQLBuildInfo.h"
#import "WQLHotdog.h"
#import "WQLHotdogToken.h"
#import "WQLHotdogCarrier.h"
#import "WQLHotdogXPC.h"
#import "WQLRouter.h"
#import <errno.h>

@interface WQLAccess ()
@property (nonatomic, strong) NSMutableSet<NSString *> *directListed;
@property (nonatomic, assign) WQLProvider lastProvider;
@end

@implementation WQLAccess

+ (instancetype)shared
{
    static WQLAccess *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [WQLAccess new];
        s.directListed = [NSMutableSet set];
    });
    return s;
}

- (void)noteProvider:(WQLProvider)provider { self.lastProvider = provider; }

- (BOOL)isDirectListed:(NSString *)dir
{
    if (!dir.length) return NO;
    return [self.directListed containsObject:dir];
}

- (void)markDirectListed:(NSString *)dir
{
    if (dir.length) [self.directListed addObject:dir];
}

- (void)releaseHandle:(int64_t)handle
{
    [[WQLEscape shared] releaseHandle:handle];
}

- (BOOL)anyProviderCanSign
{
    if ([WQLBuildInfo worseQueryOSSupported]) {
        NSString *err = nil;
        if ([[WQLEscape shared] prepareWithError:&err]) return YES;
    }
    return [WQLHotdog canSign];
}

#pragma mark - 签发

- (int64_t)grantPath:(NSString *)path provider:(WQLProvider *)outProvider
{
    self.lastProvider = WQLProviderNone;
    NSString *err = nil;
    int64_t h = [[WQLEscape shared] consumeExtensionForPath:path error:&err];
    if (outProvider) *outProvider = (h > 0) ? self.lastProvider : WQLProviderNone;
    return h;
}

#pragma mark - 发现

- (NSArray<NSString *> *)legacyList:(NSString *)dir provider:(WQLProvider *)outProv
{
    int64_t h = [[WQLEscape shared] consumeExtensionForPath:dir error:NULL];
    if (h <= 0) return nil;
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    [[WQLEscape shared] releaseHandle:h];
    if (!items) return nil;
    if (outProv) *outProv = WQLProviderWQ;
    return items;
}

/// hotd0g 返回的是完整路径，这里统一成"名字"，便于与旧路径做集合比对
- (NSArray<NSString *> *)namesFromPaths:(NSArray<NSString *> *)paths
{
    if (!paths) return nil;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:paths.count];
    for (NSString *p in paths) [out addObject:p.lastPathComponent];
    return out;
}

- (NSArray<NSString *> *)listDirectory:(NSString *)dir provider:(WQLProvider *)outProvider
{
    if (!dir.length) return nil;

    BOOL hdSupported = [WQLHotdogToken supportsPath:dir];
    BOOL hdAllowed = hdSupported && [WQLHotdog enabled] && [WQLHotdog mode] != 0;
    BOOL hdTakeover = hdAllowed && [WQLHotdog effectiveActive];

    // 影子（含"自动接管"未生效时）：只比对，不改变返回结果。
    // 例外：旧路径彻底失败（nil）而 hotd0g 列出来了——没有旧结果需要保护，
    // 此时用 hotd0g 兜底是纯收益（等价于接管档的"缺=0"门禁自动通过）。
    if (hdAllowed && !hdTakeover) {
        WQLProvider lprov = WQLProviderNone;
        NSArray *legacy = [self legacyList:dir provider:&lprov];
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        NSArray *hd = [self namesFromPaths:[WQLHotdogToken listDirectory:dir]];
        [WQLRouter noteChannel:WQLChannelHDPhotos ok:(hd != nil)
                       seconds:CFAbsoluteTimeGetCurrent() - t0];
        if (!hd) {
            WQLLogLine(@"【影子】%@  hotdog=不可用（%@）", dir.lastPathComponent, [WQLHotdogToken lastDetail]);
        } else if (!legacy) {
            WQLLogLine(@"【影子】%@ 旧路径失败，hotd0g 兜底 %lu 个",
                       dir.lastPathComponent, (unsigned long)hd.count);
            [self markDirectListed:dir];
            if (outProvider) *outProvider = WQLProviderHD;
            return hd;
        } else {
            NSSet *hset = [NSSet setWithArray:hd];
            NSSet *lset = [NSSet setWithArray:legacy ?: @[]];
            NSMutableSet *missing = [lset mutableCopy];
            [missing minusSet:hset];
            NSUInteger extra = 0;
            for (NSString *x in hset) if (![lset containsObject:x]) extra++;
            WQLLogLine(@"【影子】%@  hotdog=%lu / 旧=%lu / 差集 缺 %lu 多 %lu",
                       dir.lastPathComponent, (unsigned long)hd.count,
                       (unsigned long)legacy.count, (unsigned long)missing.count,
                       (unsigned long)extra);
        }
        if (outProvider) *outProvider = lprov;
        return legacy;
    }

    // 接管（含"wq 不可用时的自动接管"）：hotd0g 直列优先，带"缺=0"门禁
    if (hdTakeover) {
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        NSArray *hd = [self namesFromPaths:[WQLHotdogToken listDirectory:dir]];
        [WQLRouter noteChannel:WQLChannelHDPhotos ok:(hd != nil)
                       seconds:CFAbsoluteTimeGetCurrent() - t0];
        if (hd) {
            WQLProvider lprov = WQLProviderNone;
            NSArray *legacy = [self legacyList:dir provider:&lprov];
            if (!legacy) {
                [self markDirectListed:dir];
                if (outProvider) *outProvider = WQLProviderHD;
                return hd;
            }
            NSSet *hset = [NSSet setWithArray:hd];
            NSMutableSet *missing = [NSMutableSet setWithArray:legacy];
            [missing minusSet:hset];
            if (missing.count == 0) {
                [self markDirectListed:dir];
                if (outProvider) *outProvider = WQLProviderHD;
                return hd;
            }
            WQLLogLine(@"【接管】%@ hotdog 缺 %lu 个，改用旧路径",
                       dir.lastPathComponent, (unsigned long)missing.count);
            if (outProvider) *outProvider = lprov;
            return legacy;
        }
    }

    WQLProvider lprov = WQLProviderNone;
    NSArray *legacy = [self legacyList:dir provider:&lprov];
    if (outProvider) *outProvider = lprov;
    return legacy;
}

#pragma mark - 状态

- (NSString *)statusReport
{
    NSString *wq = [WQLBuildInfo worseQueryOSSupported]
        ? @"可用"
        : ([WQLBuildInfo majorVersion] < 26 ? @"不存在（<26）" : @"不可用（27.3b2 起已修）");
    NSString *err = nil;
    BOOL prepared = [[WQLEscape shared] prepareWithError:&err];

    return [NSString stringWithFormat:
            @"路由：%@\n"
            @"%@\n"
            @"worse_query：%@（符号%@）\n"
            @"%@\n"
            @"carrier：%@（%@）",
            [WQLHotdog mode] == 2 ? @"接管" : [WQLHotdog mode] == 1 ? @"影子" : @"关闭",
            [WQLBuildInfo summary],
            wq, prepared ? @"OK" : (err ?: @"缺失"),
            [WQLHotdog statusLine],
            [WQLHotdogCarrier stateName], [WQLHotdogCarrier lastDetail]];
}

@end