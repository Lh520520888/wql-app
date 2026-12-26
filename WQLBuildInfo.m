#import "WQLBuildInfo.h"
#import <sys/sysctl.h>
#import <string.h>

static NSString *gBuild = nil;

@implementation WQLBuildInfo

+ (NSString *)buildNumber {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char buf[64] = {0};
        size_t len = sizeof(buf) - 1;
        if (sysctlbyname("kern.osversion", buf, &len, NULL, 0) == 0) {
            gBuild = [NSString stringWithUTF8String:buf] ?: @"";
        }
        if (!gBuild.length) gBuild = @"";
    });
    return gBuild;
}

+ (NSInteger)majorVersion {
    return [NSProcessInfo processInfo].operatingSystemVersion.majorVersion;
}

+ (BOOL)patchedBuild:(NSString *)build {
    if (![build isKindOfClass:NSString.class] || !build.length) return NO;
    const char *s = build.UTF8String;
    if (!s) return NO;

    int major = 0, number = 0, digits = 0;
    while (*s >= '0' && *s <= '9') { major = major * 10 + (*s++ - '0'); digits++; }
    if (!digits || *s < 'A' || *s > 'Z') return NO;
    char train = *s++;
    digits = 0;
    while (*s >= '0' && *s <= '9' && digits < 6) { number = number * 10 + (*s++ - '0'); digits++; }
    if (!digits) return NO;

    // iOS 27 = 24x；更晚的版本一律视为已修
    if (major != 24) return major > 24;
    // 27.3 = 24C；27.3.1 = 24D 及以后
    if (train != 'C') return train > 'C';
    // 24C 列车：beta 24C5049d 起被修（beta 号 5xxx，正式版 <1000）
    return !(number >= 5000 && number < 5049);
}

+ (BOOL)worseQueryOSSupported {
    if ([self majorVersion] < 26) return NO;
    return ![self patchedBuild:[self buildNumber]];
}

+ (NSString *)summary {
    return [NSString stringWithFormat:@"build=%@ ios=%ld worse_query=%@",
            [self buildNumber].length ? [self buildNumber] : @"?",
            (long)[self majorVersion],
            [self worseQueryOSSupported] ? @"YES" : @"NO"];
}

@end