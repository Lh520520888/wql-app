#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, WQLHDServiceState) {
    WQLHDServiceAnswering = 0,   // 正常回包
    WQLHDServiceNotRunning,      // 4097/4099：没在跑
    WQLHDServiceNotAnswering,    // 3s 超时
    WQLHDServiceRefusing,        // EPERM：卡死，需重启设备
    WQLHDServiceUnknown,
};

/// siriactionsd（com.apple.siri.VoiceShortcuts.xpc）客户端。
/// 单飞 + 3 秒超时 + 失败记忆 5 秒；只做"解析书签拿 scope"，不解析业务数据。
@interface WQLHotdogXPC : NSObject

+ (BOOL)connectWithError:(NSString *_Nullable *_Nullable)error;

/// 发一个书签，拿回 resolved URL 与 sandbox scope
+ (BOOL)resolveBookmark:(NSData *)bm
                   path:(NSString *_Nullable *_Nullable)outPath
                  scope:(NSData *_Nullable *_Nullable)outScope
                timeout:(NSTimeInterval)timeout
                  error:(NSString *_Nullable *_Nullable)error;

+ (WQLHDServiceState)probeServiceWithSeconds:(NSTimeInterval *_Nullable)seconds
                                     detail:(NSString *_Nullable *_Nullable)detail;

+ (WQLHDServiceState)lastState;
+ (NSString *)stateName;
+ (void)reset;

@end

NS_ASSUME_NONNULL_END