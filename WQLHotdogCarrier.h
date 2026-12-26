#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, WQLCarrierState) {
    WQLCarrierMissing = 0,      // 明确没有
    WQLCarrierUnchecked,        // 还没找过 / 拿不准
    WQLCarrierReady,            // 有一份带 fp 标识的书签可用
};

/// FileProvider carrier：iOS 18 / iOS 27 上伪造路线的前置条件。
/// 顺序：已保存 → 自己 Documents → Mobile Documents → 其子目录 → File Provider Storage。
/// 失败后 300 秒内不重复搜索。
@interface WQLHotdogCarrier : NSObject

+ (WQLCarrierState)state;
+ (BOOL)ready;
+ (nullable NSData *)bookmark;
+ (nullable NSString *)blob;          // fp:/<blob>/… 里的 <blob>

+ (BOOL)adoptURL:(NSURL *)url;        // 调试页 picker 选中的文件夹
+ (void)reset;

/// 供 WQLHotdogToken 使用：ready 之外还负责"首次搜索 + 300 秒节流"
+ (BOOL)ensureWithBM:(NSData *_Nullable *_Nullable)outBM
                blob:(NSString *_Nullable *_Nullable)outBlob;

+ (NSString *)stateName;              // Missing / Unchecked / Ready
+ (NSString *)lastDetail;              // 最近一次失败原因（人话）

@end

NS_ASSUME_NONNULL_END