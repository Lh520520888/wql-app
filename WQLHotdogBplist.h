#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 只做一件事：在 CFURL 书签（binary plist）里读写某个整数 key 的值。
/// 用途：把 key 0x2070（FileProvider 标识）改写成 fp:/<blob>/<provider>/<domain>/<item>。
/// 结构不符 / 索引溢出 / 越界，一律返回 nil —— 调用方必须放弃伪造路线（不猜、不重试）。
@interface WQLHotdogBplist : NSObject

/// 读出 key 对应值的原始字节（0x2070 的值是 ASCII 字符串）
+ (nullable NSData *)recordForKey:(uint32_t)key inBookmark:(nullable NSData *)bm;

/// 改写 key 的值为一个 ASCII 字符串；成功返回新书签，失败 nil
+ (nullable NSData *)bookmark:(nullable NSData *)bm
                   settingKey:(uint32_t)key
                      toASCII:(NSString *)value;

@end

NS_ASSUME_NONNULL_END