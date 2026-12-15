#import <Foundation/Foundation.h>

/// Telegram 登录凭据抽取器。
///
/// 背景：官方 TG（以及 Swiftgram）把每个账号的 MTProto 凭据放在
///   <group>/telegram-data/account-<uid>/postbox/db/db_sqlite
/// 的 t1 表里（key 为 ASCII，value 是 NSKeyedArchiver 打包的 bplist）：
///   persistent:datacenterAuthInfoById   ← 各 DC 的 authKey / authSalt / keyId
///   persistent:authTokenById           ← 导出用的 auth token
///   persistent:datacenterAddressSetById ← DC 地址
/// 账号基础信息在 t0 表。
///
/// 整库（20~500 MB）包含着大量聊天和媒体索引，传上去既慢又易被 413 挡。
/// 这里只读不拷：打开原文件，SELECT 出 t0/t1 的这几行，写成几十 KB 的
/// auth_extract.sqlite，随 Telegram 小包一起上传。
@interface WQLTelegramAuth : NSObject

/// container: 已拿到 sandbox extension 的容器根路径（App 容器或 App Group）
/// destDir:   产物目录，写入 <destDir>/auth_extract.sqlite（已存在则追加）
/// 返回写入/更新过的文件路径数组（0 或 1 个）
+ (NSArray<NSString *> *)extractFromContainer:(NSString *)container
                                      toDir:(NSString *)destDir
                                        log:(void (^)(NSString *line))log;

+ (NSString *)human:(uint64_t)n;

@end