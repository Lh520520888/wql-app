#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// hotd0g 总闸与状态汇总。
/// 开关：Info.plist `WQLHotdogEnabled`（默认 YES）+ NSUserDefaults `WQLHotdogMode`
///       0 关闭 / 1 影子（只观测） / 2 接管
@interface WQLHotdog : NSObject

+ (BOOL)enabled;
+ (NSInteger)mode;          // 0 / 1 / 2
+ (void)setMode:(NSInteger)mode;

+ (BOOL)shadow;             // enabled && mode==1
+ (BOOL)active;             // enabled && mode==2

/// 当前能否签发（XPC 可达 且（有 carrier 或 iOS<18））
+ (BOOL)canSign;

/// 一行状态：build / XPC / carrier
+ (NSString *)statusLine;

+ (void)reset;

@end

NS_ASSUME_NONNULL_END