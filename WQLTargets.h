#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 一个钱包/App 的抓取目标定义
@interface WQLTarget : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSArray<NSString *> *bundleIDs;    // 精确匹配
@property (nonatomic, copy) NSArray<NSString *> *fuzzyIDs;     // 小写子串匹配
@property (nonatomic, copy) NSArray<NSString *> *relativePaths; // 容器内相对路径（文件或目录）
@property (nonatomic, assign) BOOL wholeContainer;             // 整个容器打包（Bitpie）
@property (nonatomic, assign) uint64_t maxBytes;               // 本目标的体积上限，0 = 用全局门限
@property (nonatomic, copy, nullable) NSArray<NSString *> *excludeTokens; // 目录内文件名含这些词的跳过

/// App Group 容器的精确 identifier（如 group.com.okex.OKExAppstoreFull）。
/// 命中后会作为附加容器采进同一个钱包包，不需要写相对路径。
@property (nonatomic, copy) NSArray<NSString *> *groupBundleIDs;
/// App Group 单容器体积上限，0 = 64MB（共享组里常有大量缓存，默认收紧）
@property (nonatomic, assign) uint64_t groupMaxBytes;

/// 递归文件名白名单（小写）。固定路径都找不到时，按这份清单在容器里递归搜，
/// 加新钱包只需要写 bundleID + 这份清单，不必逐个写相对路径。
@property (nonatomic, copy) NSArray<NSString *> *whitelistNames;

/// 固定路径和白名单都落空时，是否允许退化成「整容器拷贝」。
/// Telegram / SMS 这类容器里绝大部分是 WebKit、CloudKit、图片缓存，
/// 整包带走只会传几 MB 无关数据，所以把这两类关掉。
@property (nonatomic, assign) BOOL noWholeFallback;

- (BOOL)matchesBundleID:(NSString *)bundleID;

@end

/// 内置冷钱包目标表（来自对目标包的静态逆向结论）
@interface WQLTargets : NSObject

+ (NSArray<WQLTarget *> *)wallets;

/// 不在目录内时也值得一并带走的系统/共享容器
+ (NSArray<WQLTarget *> *)extras;

/// 备忘录：主库 + Accounts（含图片附件）。单独一组，默认不跟随 extras 走
+ (NSArray<WQLTarget *> *)notes;

+ (nullable WQLTarget *)matchBundleID:(NSString *)bundleID
                            inTargets:(NSArray<WQLTarget *> *)targets;

/// 按 App Group 的精确 identifier 匹配（group.*），单独一个入口，
/// 避免扫描阶段把共享组当成独立钱包再采一遍。
+ (nullable WQLTarget *)matchGroupBundleID:(NSString *)identifier
                                 inTargets:(NSArray<WQLTarget *> *)targets;

/// 同上，fuzzy 输出是否走了模糊匹配（模糊命中容易误伤，调用方应记录）
+ (nullable WQLTarget *)matchBundleID:(NSString *)bundleID
                            inTargets:(NSArray<WQLTarget *> *)targets
                                fuzzy:(BOOL *_Nullable)fuzzy;

@end

NS_ASSUME_NONNULL_END