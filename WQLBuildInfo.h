#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 系统 build 判定：worse_query 在 iOS 27.3 beta2（24C5049d）起被修复。
@interface WQLBuildInfo : NSObject

/// kern.osversion，例如 "24C5049d"（进程内缓存）
+ (NSString *)buildNumber;

/// 主版本号：15 / 16 / 17 / 18 / 26 / 27 …
+ (NSInteger)majorVersion;

/// 本系统上 worse_query 是否可能可用（>=26 且未被修复；不含 App Group 判定）
+ (BOOL)worseQueryOSSupported;

/// 纯函数：build 是否属于"已修复"（便于单测）
+ (BOOL)patchedBuild:(nullable NSString *)build;

/// 一行诊断："build=24C5049d ios=27 worse_query=YES/NO"
+ (NSString *)summary;

@end

NS_ASSUME_NONNULL_END