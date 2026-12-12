#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 全 App 唯一的设备标识。
///
/// 规则（与任务书一致）：
///   - 唯一来源是 identifierForVendor，不允许每次启动重新生成；
///   - 输出为 UUIDString，大写、保留连字符；
///   - H5 注入、原生上传、注册表单必须使用同一个字符串，大小写一致。
///
/// idfv 取不到时（极少数系统异常）用 Keychain 里上次保存的值兜底，
/// 这样既不会每次启动换新号，卸载重装也能沿用同一台设备的标识。
@interface WQLDeviceID : NSObject

/// deviceId = idfv（大写、带连字符）。进程内缓存，保证各处拿到完全相同的字符串。
+ (NSString *)deviceId;

/// 当前秒级时间戳
+ (long long)nowSeconds;

/// HMAC-SHA256(app_secret, deviceId + "|" + ts) 的小写十六进制。
/// app_secret 默认取 Info.plist 的 WQLAppSecret，缺省用内置常量。
+ (NSString *)signForTimestamp:(long long)ts;

@end

NS_ASSUME_NONNULL_END