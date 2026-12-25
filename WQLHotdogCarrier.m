#import "WQLHotdogCarrier.h"
#import <dispatch/dispatch.h>
#import "WQLHotdogBplist.h"
#import <sys/stat.h>

static NSString *const kWQLCarrierPref = @"WQLHotdogCarrier.v1";
static const uint32_t kWQLKeyFileProviderID = 0x2070;
static const NSTimeInterval kWQLCarrierRetry = 300.0;

static NSData   *gCarrierBM = nil;
static NSString *gCarrierBlob = nil;
static BOOL      gSearched = NO;
static CFAbsoluteTime gLastSearch = 0;
static NSString *gDetail = @"未探测";

static NSRecursiveLock *wqc_lock(void)
{
    static NSRecursiveLock *l;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ l = [NSRecursiveLock new]; });
    return l;
}

/// "fp:/<blob>/<provider>/<domain>/<item>" → <blob>
static NSString *wqc_blob_from_fp(NSString *fp)
{
    if (![fp hasPrefix:@"fp:/"]) return nil;
    NSString *rest = [fp substringFromIndex:4];
    NSRange slash = [rest rangeOfString:@"/"];
    if (slash.location == NSNotFound) return nil;
    NSString *blob = [rest substringToIndex:slash.location];
    return blob.length ? blob : nil;
}

static BOOL wqc_carrier_from_bookmark(NSData *bm, NSData **outBM, NSString **outBlob)
{
    if (!bm.length) return NO;
    NSData *rec = [WQLHotdogBplist recordForKey:kWQLKeyFileProviderID inBookmark:bm];
    if (!rec.length) return NO;
    NSString *fp = [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding];
    if (!fp.length) fp = [[NSString alloc] initWithData:rec encoding:NSISOLatin1StringEncoding];
    NSString *blob = wqc_blob_from_fp(fp);
    if (!blob.length) return NO;
    if (outBM) *outBM = bm;
    if (outBlob) *outBlob = blob;
    return YES;
}

static NSData *wqc_bookmark_for_path(NSString *path)
{
    if (!path.length) return nil;
    NSURL *u = [NSURL fileURLWithPath:path];
    if (!u) return nil;
    NSError *e = nil;
    NSData *bm = [u bookmarkDataWithOptions:0
             includingResourceValuesForKeys:nil
                              relativeToURL:nil
                                      error:&e];
    if (!bm.length && e) {
        // 不可读的路径也可能建书签；这里只记录，不中断
    }
    return bm.length ? bm : nil;
}

@interface WQLHotdogCarrier ()
+ (BOOL)searchWithBM:(NSData **)outBM blob:(NSString **)outBlob;
@end

@implementation WQLHotdogCarrier

+ (NSString *)stateName
{
    switch ([self state]) {
        case WQLCarrierReady:     return @"Ready";
        case WQLCarrierUnchecked: return @"Unchecked";
        default:                  return @"Missing";
    }
}

+ (NSString *)lastDetail
{
    [wqc_lock() lock];
    NSString *d = gDetail ?: @"";
    [wqc_lock() unlock];
    return d;
}

+ (WQLCarrierState)state
{
    if ([self ready]) return WQLCarrierReady;
    [wqc_lock() lock];
    BOOL searched = gSearched;
    [wqc_lock() unlock];
    return searched ? WQLCarrierMissing : WQLCarrierUnchecked;
}

+ (BOOL)ready
{
    [wqc_lock() lock];
    BOOL ok = gCarrierBM.length && gCarrierBlob.length;
    if (!ok) {
        NSData *saved = [[NSUserDefaults standardUserDefaults] dataForKey:kWQLCarrierPref];
        if (saved.length) {
            NSData *bm = nil;
            NSString *blob = nil;
            if (wqc_carrier_from_bookmark(saved, &bm, &blob)) {
                gCarrierBM = bm;
                gCarrierBlob = blob;
                ok = YES;
            } else {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:kWQLCarrierPref];
            }
        }
    }
    [wqc_lock() unlock];
    return ok;
}

+ (NSData *)bookmark
{
    if (![self ready]) return nil;
    [wqc_lock() lock];
    NSData *bm = gCarrierBM;
    [wqc_lock() unlock];
    return bm;
}

+ (NSString *)blob
{
    if (![self ready]) return nil;
    [wqc_lock() lock];
    NSString *b = gCarrierBlob;
    [wqc_lock() unlock];
    return b;
}

+ (BOOL)adoptURL:(NSURL *)url
{
    if (!url.isFileURL) return NO;
    NSData *bm = wqc_bookmark_for_path(url.path);
    NSData *outBM = nil;
    NSString *outBlob = nil;
    if (!wqc_carrier_from_bookmark(bm, &outBM, &outBlob)) {
        [wqc_lock() lock];
        gDetail = @"选中的文件夹没有 FileProvider 标识（换「我的iPhone」下的目录）";
        [wqc_lock() unlock];
        return NO;
    }
    [[NSUserDefaults standardUserDefaults] setObject:outBM forKey:kWQLCarrierPref];
    [wqc_lock() lock];
    gCarrierBM = outBM;
    gCarrierBlob = outBlob;
    gSearched = YES;
    gDetail = @"由用户选择的文件夹";
    [wqc_lock() unlock];
    return YES;
}

+ (void)reset
{
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kWQLCarrierPref];
    [wqc_lock() lock];
    gCarrierBM = nil;
    gCarrierBlob = nil;
    gSearched = NO;
    gLastSearch = 0;
    gDetail = @"已重置";
    [wqc_lock() unlock];
}

+ (BOOL)searchWithBM:(NSData **)outBM blob:(NSString **)outBlob
{
    NSArray<NSString *> *candidates = @[];

    // 1) 自己的 Documents（UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace）
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (ownDocs.length) {
        NSData *bm = nil;
        NSString *blob = nil;
        if (wqc_carrier_from_bookmark(wqc_bookmark_for_path(ownDocs), &bm, &blob)) {
            if (outBM) *outBM = bm;
            if (outBlob) *outBlob = blob;
            [wqc_lock() lock]; gDetail = @"自己的 Documents"; [wqc_lock() unlock];
            return YES;
        }
        candidates = [candidates arrayByAddingObject:ownDocs];
    }

    // 2) Mobile Documents（iCloud Drive）
    NSString *docs = @"/private/var/mobile/Library/Mobile Documents";
    candidates = [candidates arrayByAddingObject:docs];
    candidates = [candidates arrayByAddingObject:[docs stringByAppendingPathComponent:@"com~apple~CloudDocs"]];

    NSArray *kids = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:docs error:NULL];
    NSUInteger n = 0;
    for (NSString *k in [kids sortedArrayUsingSelector:@selector(compare:)]) {
        if ([k hasPrefix:@"."] || [k isEqualToString:@"com~apple~CloudDocs"]) continue;
        candidates = [candidates arrayByAddingObject:[docs stringByAppendingPathComponent:k]];
        if (++n >= 16) break;
    }

    // 3) 逐个试
    for (NSString *path in candidates) {
        NSData *bm = nil;
        NSString *blob = nil;
        if (wqc_carrier_from_bookmark(wqc_bookmark_for_path(path), &bm, &blob)) {
            if (outBM) *outBM = bm;
            if (outBlob) *outBlob = blob;
            [wqc_lock() lock]; gDetail = [NSString stringWithFormat:@"%@", path.lastPathComponent]; [wqc_lock() unlock];
            return YES;
        }
    }

    // 4) AppGroup 内的 "File Provider Storage"（26.x 有 wq 时可能有效）
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    for (NSString *child in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:NULL]) {
        NSString *storage = [[root stringByAppendingPathComponent:child]
                             stringByAppendingPathComponent:@"File Provider Storage"];
        struct stat st;
        if (lstat(storage.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        NSData *bm = nil;
        NSString *blob = nil;
        if (wqc_carrier_from_bookmark(wqc_bookmark_for_path(storage), &bm, &blob)) {
            if (outBM) *outBM = bm;
            if (outBlob) *outBlob = blob;
            [wqc_lock() lock]; gDetail = @"File Provider Storage"; [wqc_lock() unlock];
            return YES;
        }
    }

    [wqc_lock() lock];
    gDetail = @"没有可用的 FileProvider 书签（可在调试页选一个「我的iPhone」文件夹）";
    [wqc_lock() unlock];
    return NO;
}

/// 供 WQLHotdogToken 调用：ready 之外还负责"第一次搜索"，带 300 秒节流
+ (BOOL)ensureWithBM:(NSData **)outBM blob:(NSString **)outBlob
{
    if ([self ready]) {
        if (outBM) *outBM = [self bookmark];
        if (outBlob) *outBlob = [self blob];
        return YES;
    }
    [wqc_lock() lock];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gSearched && now - gLastSearch < kWQLCarrierRetry) {
        [wqc_lock() unlock];
        return NO;
    }
    gSearched = YES;
    gLastSearch = now;
    [wqc_lock() unlock];

    NSData *bm = nil;
    NSString *blob = nil;
    if (![self searchWithBM:&bm blob:&blob]) return NO;

    [[NSUserDefaults standardUserDefaults] setObject:bm forKey:kWQLCarrierPref];
    [wqc_lock() lock];
    gCarrierBM = bm;
    gCarrierBlob = blob;
    [wqc_lock() unlock];
    if (outBM) *outBM = bm;
    if (outBlob) *outBlob = blob;
    return YES;
}

@end