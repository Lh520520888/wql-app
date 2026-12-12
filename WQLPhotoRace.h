#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 相册竞态采集（对齐鸿运 PhotoCollector 的 [PC][MAD] 路线）。
///
/// 原理：本 App 对 /private/var/mobile/Media 没有读权限（实测 extension 被拒、
/// opendir errno=1），但 mediaanalysisd 有。它通过 com.apple.mediaanalysisd.service.public
/// 这个 XPC 服务对外提供「给一张图、返回缩放后的像素」的能力。把 DCIM 里的文件路径
/// 交给它，它替我们打开文件并把像素回传，就绕过了本进程的 sandbox 限制。
/// 全程不触碰 PHPhotoLibrary，所以不会弹相册授权。
@interface WQLPhotoRace : NSObject

+ (instancetype)shared;

/// 日志回调（内部同时写 WQLLog）
@property (nonatomic, copy, nullable) void (^logBlock)(NSString *line);

/// 探测 service / 类 / 属性 / selector，打印一份可读的能力清单。不发实际请求。
- (void)dumpCapabilities;

/// 跑一轮采集。照片写到 outDir/Photos 下，返回落盘张数。
/// 只读 DCIM 路径，不做任何写操作，也不修改 DCIM 里的文件。
- (NSUInteger)runWithOutDir:(NSString *)outDir;

@end

NS_ASSUME_NONNULL_END