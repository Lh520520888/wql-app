#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// hotd0g 的返回码**独立命名空间**（-101…-105），不得复用 WQLStatus 的 -1…-6。
typedef NS_ENUM(int64_t, WQLHDStatus) {
    WQLHDStatusUnsupported = -101,   // 路径不在可达根内
    WQLHDStatusNoService   = -102,   // siriactionsd 不可达
    WQLHDStatusNoInode     = -103,   // 取不到 inode
    WQLHDStatusNoToken     = -104,   // 无 token / 无 carrier
    WQLHDStatusNoOpen      = -105,   // token 打不开目标
};

/// hotd0g 通道：伪造 FileProvider 标识 → siriactionsd 解析 → sandbox scope。
/// 可达：/private/var/mobile、/Containers、/Media、/Library（iOS 27）。
@interface WQLHotdogToken : NSObject

+ (BOOL)supportsPath:(NSString *)path;

/// shim（hotd0g 官方 Photos 原语）是否可用：用 Containers 下一个真实目录实测，60s 缓存
+ (BOOL)shimAvailable;

/// >0 = sandbox extension handle；<0 = WQLHDStatus
+ (int64_t)tokenForPath:(NSString *)path detail:(NSString *_Nullable *_Nullable)detail;

/// 授权后直接列目录（失败返回 nil，不返回部分结果）
+ (nullable NSArray<NSString *> *)listDirectory:(NSString *)path;

+ (void)releaseHandle:(int64_t)handle;
+ (NSString *)lastDetail;
+ (void)reset;

@end

NS_ASSUME_NONNULL_END