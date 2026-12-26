#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, WQLProvider) {
    WQLProviderNone = 0,
    WQLProviderWQ,      // worse_query
    WQLProviderHD,      // hotd0g
};

/// 两个独立入口：发现（hotd0g 直列优先）与签发（wq 优先）。
/// 影子模式下只比对、不改变任何采集路径。
@interface WQLAccess : NSObject

+ (instancetype)shared;

/// 签发：内部走 WQLEscape（含 hotd0g 兜底），返回 handle / WQLStatus
- (int64_t)grantPath:(NSString *)path provider:(WQLProvider *_Nullable)outProvider;

/// 发现：列父目录（hotd0g 直列优先；影子模式只比对并返回旧结果）
- (nullable NSArray<NSString *> *)listDirectory:(NSString *)dir
                                       provider:(WQLProvider *_Nullable)outProvider;

- (void)releaseHandle:(int64_t)handle;

/// 至少有一条腿能签（inode 扫描前的门禁）
- (BOOL)anyProviderCanSign;

- (BOOL)isDirectListed:(NSString *)dir;
- (void)markDirectListed:(NSString *)dir;

/// 多行状态（调试页 / 日志）
- (NSString *)statusReport;

/// 由 WQLEscape 在用 hotd0g 成功时回报，便于日志归因
- (void)noteProvider:(WQLProvider)provider;

@end

NS_ASSUME_NONNULL_END