#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 直接向 containermanagerd 询问已安装 App / 扩展 / App Group 的容器路径与标识。
/// 不依赖 inode 扫描，也不依赖 LaunchServices 数据库；枚举本身不需要 sandbox token。
///
/// 实测（参考 WQ Files / WQAccess.m）：部分版本只返回本应用自己的容器，
/// 这时本类返回 nil，调用方应回退到 CSStore 索引或 inode 扫描。
@interface WQLContainerQuery : NSObject

+ (instancetype)shared;

/// 是否输出每个 class 的命中数（默认 NO，排障时打开）。
@property (nonatomic, assign) BOOL verboseLogging;

/// 返回「容器路径 → identifier（bundleId / group id）」。
/// 路径已规范化为 /private/var/... 且无尾斜杠。
/// 只保留 Data/Application、Data/PluginKitPlugin、Shared/AppGroup 三类容器。
/// 不可用（库缺失 / 只返回本应用容器 / 枚举为空）时返回 nil，summary 给出原因。
- (nullable NSDictionary<NSString *, NSString *> *)containerMapWithSummary:
    (NSString *_Nullable *_Nullable)summary;

@end

NS_ASSUME_NONNULL_END