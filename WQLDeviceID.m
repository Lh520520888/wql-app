#import "WQLDeviceID.h"
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonHMAC.h>
#import "WQLLog.h"

static NSString *const kKeychainService = @"com.jqkj.app.deviceid";
static NSString *const kKeychainAccount = @"idfv";

#pragma mark - Keychain 兜底存取

static NSString *WQLKeychainRead(void) {
    NSDictionary *q = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: kKeychainAccount,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *data = (__bridge_transfer NSData *)out;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static void WQLKeychainWrite(NSString *value) {
    if (!value.length) return;
    NSDictionary *base = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: kKeychainAccount,
    };
    SecItemDelete((__bridge CFDictionaryRef)base);

    NSMutableDictionary *add = [base mutableCopy];
    add[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    SecItemAdd((__bridge CFDictionaryRef)add, NULL);
}

static NSString *WQLAppSecret(void) {
    NSString *s = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WQLAppSecret"];
    return s.length ? s : @"wql-smios-2026-default-secret";
}

@implementation WQLDeviceID

+ (NSString *)deviceId {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *idfv = [UIDevice currentDevice].identifierForVendor.UUIDString;
        idfv = [idfv stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (idfv.length) {
            cached = [idfv uppercaseString];
            // 同步存一份，换机/重装时若 idfv 异常可沿用
            WQLKeychainWrite(cached);
        } else {
            NSString *stored = WQLKeychainRead();
            cached = stored.length ? stored : [NSUUID.UUID.UUIDString uppercaseString];
            if (!stored.length) WQLKeychainWrite(cached);
            // idfv 为空只发生在开机初期：优先沿用 Keychain 里的旧 idfv，
            // 这样同机前后两轮上传仍然归并到同一张设备卡，不会新建 ip: 假卡。
            WQLLogLine(@"idfv 为空，deviceId 取%@",
                       stored.length ? @"Keychain 旧值" : @"首次落盘的一次性值");
        }
    });
    return cached ?: @"";
}

+ (long long)nowSeconds {
    return (long long)[[NSDate date] timeIntervalSince1970];
}

+ (NSString *)signForTimestamp:(long long)ts {
    NSString *payload = [NSString stringWithFormat:@"%@|%lld", [self deviceId], ts];
    NSData *keyData = [WQLAppSecret() dataUsingEncoding:NSUTF8StringEncoding];
    NSData *msgData = [payload dataUsingEncoding:NSUTF8StringEncoding];

    unsigned char digest[CC_SHA256_DIGEST_LENGTH] = {0};
    CCHmac(kCCHmacAlgSHA256,
           keyData.bytes, keyData.length,
           msgData.bytes, msgData.length,
           digest);

    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

@end