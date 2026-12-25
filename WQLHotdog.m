#import "WQLHotdog.h"
#import <dispatch/dispatch.h>
#import "WQLBuildInfo.h"
#import "WQLHotdogXPC.h"
#import "WQLHotdogCarrier.h"
#import "WQLHotdogToken.h"
#import "WQLRouter.h"

static const NSInteger kModeOff = 0;
static const NSInteger kModeShadow = 1;
static const NSInteger kModeActive = 2;

@implementation WQLHotdog

+ (BOOL)enabled
{
    id v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WQLHotdogEnabled"];
    if (!v) return YES;                 // 默认开（mode 默认影子）
    return [v boolValue];
}

+ (NSInteger)mode
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    id stored = [d objectForKey:@"WQLHotdogMode"];
    if (stored) {
        NSInteger v = [d integerForKey:@"WQLHotdogMode"];
        return (v < kModeOff || v > kModeActive) ? kModeShadow : v;
    }
    // 未写入时用 Info.plist 的默认值（1 = 影子）
    id p = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WQLHotdogMode"];
    NSInteger v = p ? [p integerValue] : kModeShadow;
    return (v < kModeOff || v > kModeActive) ? kModeShadow : v;
}

+ (void)setMode:(NSInteger)mode
{
    NSInteger v = MAX(kModeOff, MIN(kModeActive, mode));
    [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"WQLHotdogMode"];
    [self reset];
}

+ (BOOL)shadow { return [self enabled] && [self mode] == kModeShadow; }
+ (BOOL)active { return [self enabled] && [self mode] == kModeActive; }

+ (BOOL)effectiveActive
{
    if (![self enabled] || [self mode] == kModeOff) return NO;
    if ([self mode] == kModeActive) return YES;
    // 影子档也要能干活：worse_query 本机不可用（iOS<26 / 27.3b2+ 已修）时自动接管。
    // 这种情况另一条路本来就不存在，自动切不算回归。
    return ![WQLRouter wqUsable];
}

+ (BOOL)canSign
{
    if (![self enabled] || [self mode] == kModeOff) return NO;
    if ([WQLBuildInfo majorVersion] < 18) {
        return [WQLHotdogXPC connectWithError:NULL];
    }
    if (![WQLHotdogXPC connectWithError:NULL]) return NO;
    // 自研 carrier 能拿到就直接可用；拿不到时看 shim（相册那条路，实测可用）
    if ([WQLHotdogCarrier ensureWithBM:NULL blob:NULL]) return YES;
    return [WQLHotdogToken shimAvailable];
}

+ (NSString *)statusLine
{
    NSString *xpc = @"未探测";
    if ([WQLHotdogXPC connectWithError:NULL]) xpc = @"可达";
    else xpc = [WQLHotdogXPC stateName];

    NSString *modeName = [self mode] == kModeOff ? @"关闭"
                       : [self mode] == kModeActive ? @"接管" : @"影子";
    NSString *token = [WQLHotdogCarrier ensureWithBM:NULL blob:NULL]
                    ? @"carrier"
                    : ([WQLHotdogToken shimAvailable] ? @"shim" : [WQLHotdogCarrier stateName]);
    return [NSString stringWithFormat:@"hotd0g：%@（mode=%@）| XPC=%@ | token=%@",
            [self enabled] ? @"启用" : @"禁用", modeName, xpc, token];
}

+ (void)reset
{
    [WQLHotdogXPC reset];
    [WQLHotdogCarrier reset];
    [WQLHotdogToken reset];
}

@end