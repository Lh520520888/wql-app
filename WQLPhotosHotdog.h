#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    NSUInteger dirs;
    NSUInteger photos;
    NSUInteger videos;
} WQLDCIMCount;

/// 相册采集（hotd0g 直读 DCIM）：只采图片，一张一张传，去重 + 断点续传。
/// 状态文件放在 photosRoot 下：_seen.json（已成功）/ _pending.json（待续传）。
@interface WQLPhotosHotdog : NSObject

+ (BOOL)available;

/// 只读统计（readdir 数扩展名，不 stat）
+ (WQLDCIMCount)survey;

/// 相册状态固定目录（Documents/wql_out/_photos_state），去重与断点都在这里
+ (NSString *)stateRoot;

/// 还未传成功的条目数（_pending 按 _seen 剔除后的剩余）
+ (NSUInteger)pendingCount;

/// 已成功记录条数（_seen.jsonl + _seen.json 合并后的条数）
+ (NSUInteger)seenCount;

/// 并发防重：另一条通道（启动续传 vs 扫描的相册阶段）正在传/已排队的条目。
/// 入队时 mark，完成（成功或失败）时 clear；planInRoot 会跳过这些条目。
+ (BOOL)isInFlight:(NSString *)rel;
+ (void)markInFlight:(NSString *)rel;
+ (void)clearInFlight:(NSString *)rel;

/// 缩略图总数（PhotoData/Thumbnails + DCIM/.Thumbnails，.ithmb 等）
+ (NSUInteger)thumbnailCount;

/// Photos.sqlite 资产统计：{ total, cloud: { 状态: 张数 }, hasCloudColumn }
+ (NSDictionary<NSString *, id> *)librarySummary;

/// 直传前确保原件真的能读：不能读就按 父目录 → 自身 逐级补签
+ (BOOL)ensureReadable:(NSString *)path;

/// 待采清单：_pending 优先，其后是新增；已去重并受 maxPhotos / maxBytes 约束
+ (NSArray<NSDictionary<NSString *, id> *> *)planInRoot:(NSString *)photosRoot
                                                 since:(NSTimeInterval)since
                                             maxPhotos:(NSUInteger)maxPhotos
                                                 limit:(uint64_t)maxBytes
                                               skipped:(NSUInteger *_Nullable)skippedOut;

/// 复制单张到 stage（文件名 <sub>_<name>），成功返回目标路径
+ (nullable NSString *)stageItem:(NSDictionary<NSString *, id> *)item
                           toRoot:(NSString *)stageRoot;

+ (void)markSeen:(NSDictionary<NSString *, id> *)item root:(NSString *)photosRoot;
+ (void)keepPending:(NSDictionary<NSString *, id> *)item root:(NSString *)photosRoot;
+ (void)resetStateInRoot:(NSString *)photosRoot;

+ (NSString *)statusLine;

@end

NS_ASSUME_NONNULL_END