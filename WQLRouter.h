#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 统一决策矩阵里的通道编号（与 WQLHDStatus 命名空间无关）
typedef NS_ENUM(NSInteger, WQLChannel) {
    WQLChannelNone       = 0,
    WQLChannelWorseQuery = 1,   // worse_query（26.0–27.3 beta1）
    WQLChannelHDPhotos   = 2,   // hotd0g Photos 原语（shim）
    WQLChannelHDFid      = 3,   // hotd0g LocalStorage fid
    WQLChannelHDPlain    = 4,   // plain bookmark（15–17）
};

/// 统一决策矩阵：
///   - 启动预检：wq / shim / carrier / XPC 一次性定档（300s 内复用）
///   - 测速择优：记录每条通道的成功率与耗时，wq 与 hotd0g 谁快谁先上
///   - 互相兜底：任一路失败即落到下一路，最终结果与耗时都写日志
@interface WQLRouter : NSObject

/// 幂等预检（启动、每次扫描前都可调，300s 内只跑一次）
+ (void)preflightIfNeeded;
+ (void)preflightForce;

+ (BOOL)wqUsable;         // worse_query 这条通道本机/本系统大概率可用
+ (BOOL)hotdogUsable;     // shim 或 carrier 至少一条可用
+ (BOOL)shimUsable;
+ (BOOL)carrierUsable;

/// 测速结果：hotd0g 比 wq 快 15% 以上才让它先上；wq 不可用时永远先 hotd0g
+ (BOOL)hotdogFirst;

/// 统一 hotd0g 入口：计时 + 成功率记账 + 结果日志
+ (int64_t)acquireHotdogForPath:(NSString *)path detail:(NSString *_Nullable *_Nullable)detail;

+ (void)noteChannel:(WQLChannel)ch ok:(BOOL)ok seconds:(double)sec;

/// 一行汇总（写日志 / 状态页）
+ (NSString *)report;
+ (NSDictionary<NSString *, id> *)snapshot;

@end

NS_ASSUME_NONNULL_END