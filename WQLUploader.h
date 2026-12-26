#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 采集结果上传：打包成 zip 后 multipart/form-data POST 到端点。
/// 设计要点：
///   - 整个输出目录打成 zip 上传，避免逐文件拖慢
///   - 失败重试 3 次（1s/2s/3s 退避）
///   - 单文件上限可配（默认 64MB，zip 放宽到 600MB）
@interface WQLUploader : NSObject

+ (instancetype)shared;

/// 完整上传地址，如 https://example.com/api/upload
@property (nonatomic, copy, nullable) NSString *endpoint;

/// 单文件上传上限，默认 64MB
@property (nonatomic, assign) uint64_t maxFileBytes;

/// 日志回调（内部同时会调用 WQLLogLine 落盘）
@property (nonatomic, copy, nullable) void (^logBlock)(NSString *line);

/// 递归上传目录下所有文件。completion 回到主线程。
- (void)uploadDirectory:(NSString *)dir
             completion:(void (^_Nullable)(NSUInteger ok, NSUInteger failed))completion;

/// 单文件直传：原文件直接 multipart 上传，不打包、不压缩（相册 / 缩略图用）。
/// 同步方法，请在后台线程调用。
- (BOOL)uploadFile:(NSString *)path
          relative:(NSString *)rel
          filename:(NSString *)filename
              kind:(nullable NSString *)kind;

/// 单独上传一份日志文件：走完整 multipart，文件名固定为 wql_log_<idfv8>_<yyyyMMdd_HHmmss>.txt，
/// 服务端按普通附件落盘，不用从 zip 里解。超过 8MB 只取尾部。
/// completion 回到主线程。
- (void)uploadLogFile:(NSString *)path completion:(void (^_Nullable)(BOOL ok))completion;

/// 上传一份 JSON（注册/登录表单）：文件名为 cover_register_<毫秒>.json，
/// multipart 里额外带 kind 字段。失败时落到 Documents/wql_auth_pending，
/// 下次上传目录前会自动补传。同步方法，请在后台线程调用。
- (BOOL)uploadJSONNow:(NSDictionary *)json kind:(NSString *)kind;

/// 补传之前失败暂存的注册/登录表单。同步方法，请在后台线程调用。
- (void)flushPendingAuthForms;

/// 中止当前上传
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
