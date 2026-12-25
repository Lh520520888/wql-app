#import "WQLHotdogCarrier.h"
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import "WQLHotdogBplist.h"
#import "WQLHotdogXPC.h"
#import "WQLLog.h"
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

static NSData *wqc_bookmark_for_path(NSString *path);

/// "fp:/<blob>/<provider>/<domain>/<item>" → <blob>
/// 注意：blob 是 base64，本身可能含 "/"，所以按 "/com." 切，不能取第一个 "/"。
static NSString *wqc_blob_from_fp(NSString *fp)
{
    if (![fp hasPrefix:@"fp:/"]) return nil;
    NSRange provider = [fp rangeOfString:@"/com." options:0 range:NSMakeRange(4, fp.length - 4)];
    if (provider.location != NSNotFound && provider.location > 4) {
        NSString *blob = [fp substringWithRange:NSMakeRange(4, provider.location - 4)];
        if (blob.length) return blob;
    }
    NSArray<NSString *> *parts = [fp componentsSeparatedByString:@"/"];
    return (parts.count >= 4 && [parts[1] length]) ? parts[1] : nil;
}

typedef int64_t (*wqc_consume_t)(const char *);
typedef int     (*wqc_release_t)(int64_t);

static int64_t wqc_consume_scope(NSData *scope)
{
    static wqc_consume_t consume;
    static wqc_release_t release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libsandbox.dylib", RTLD_LAZY) ?: dlopen(NULL, RTLD_LAZY);
        if (h) {
            consume = (wqc_consume_t)dlsym(h, "sandbox_extension_consume");
            release = (wqc_release_t)dlsym(h, "sandbox_extension_release");
        }
        (void)release;
    });
    if (!consume || !scope.length) return -1;
    return consume(scope.bytes);
}

static void wqc_release_scope(int64_t handle)
{
    if (handle <= 0) return;
    static wqc_release_t release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libsandbox.dylib", RTLD_LAZY) ?: dlopen(NULL, RTLD_LAZY);
        if (h) release = (wqc_release_t)dlsym(h, "sandbox_extension_release");
    });
    if (release) release(handle);
}

/// 试一个路径：建书签 → 找 0x2070 → 拆 blob。每步都写日志。
static BOOL wqc_try_path(NSString *path, NSString *label, NSData **outBM, NSString **outBlob)
{
    NSData *bm = wqc_bookmark_for_path(path);
    if (!bm.length) {
        WQLLogLine(@"hotdog: carrier %@：建书签失败", label);
        return NO;
    }
    NSData *rec = [WQLHotdogBplist recordForKey:kWQLKeyFileProviderID inBookmark:bm];
    if (!rec.length) {
        WQLLogLine(@"hotdog: carrier %@：书签里没有 0x2070（长度 %lu，可能不是 FileProvider 域）",
                   label, (unsigned long)bm.length);
        return NO;
    }
    NSString *fp = [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding];
    NSString *blob = wqc_blob_from_fp(fp);
    if (!blob.length) {
        WQLLogLine(@"hotdog: carrier %@：0x2070 不是 fp:/ 标识（前 12 字节 %@）",
                   label, [fp substringToIndex:MIN((NSUInteger)12, fp.length)]);
        return NO;
    }
    if (outBM) *outBM = bm;
    if (outBlob) *outBlob = blob;
    WQLLogLine(@"hotdog: carrier 来自 %@", label);
    return YES;
}

/// 目录本身 + 前 16 个子项（可递归一层）
static BOOL wqc_scan_dir(NSString *dir, NSUInteger depth, NSData **outBM, NSString **outBlob)
{
    if (wqc_try_path(dir, dir.lastPathComponent, outBM, outBlob)) return YES;
    if (!depth) return NO;
    NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    if (!entries) { WQLLogLine(@"hotdog: carrier 扫描 %@：不可读", dir.lastPathComponent); return NO; }
    NSUInteger checked = 0;
    for (NSString *e in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([e hasPrefix:@"."]) continue;
        NSString *child = [dir stringByAppendingPathComponent:e];
        if (wqc_try_path(child, child.lastPathComponent, outBM, outBlob)) return YES;
        if (depth > 1 && wqc_scan_dir(child, depth - 1, outBM, outBlob)) return YES;
        if (++checked >= 16) break;
    }
    return NO;
}

#pragma mark - 搜索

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
    NSFileManager *fm = [NSFileManager defaultManager];

    // 1) 自己的 Documents：本目录 + 前 16 个子项（深度 2）
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    WQLLogLine(@"hotdog: carrier 搜索开始（ownDocs=%@）", ownDocs ?: @"nil");
    if (ownDocs.length) {
        if (wqc_try_path(ownDocs, @"自己Documents", outBM, outBlob)) {
            [wqc_lock() lock]; gDetail = @"自己的 Documents"; [wqc_lock() unlock];
            return YES;
        }
        if (wqc_scan_dir(ownDocs, 2, outBM, outBlob)) {
            [wqc_lock() lock]; gDetail = @"自己的 Documents 子目录"; [wqc_lock() unlock];
            return YES;
        }
    }

    // 2) Mobile Documents：先直接试，再 bootstrap 后扫子目录
    NSString *docs = @"/private/var/mobile/Library/Mobile Documents";
    if (wqc_try_path(docs, @"Mobile Documents", outBM, outBlob)) {
        [wqc_lock() lock]; gDetail = @"Mobile Documents"; [wqc_lock() unlock];
        return YES;
    }
    NSData *dbm = wqc_bookmark_for_path(docs);
    if (dbm.length) {
        NSData *scope = nil;
        NSString *resolved = nil, *err = nil;
        if ([WQLHotdogXPC resolveBookmark:dbm path:&resolved scope:&scope timeout:4.0 error:&err]) {
            int64_t h = wqc_consume_scope(scope);
            WQLLogLine(@"hotdog: Mobile Documents bootstrap %@", h > 0 ? @"ok" : @"失败");
            NSArray *kids = [fm contentsOfDirectoryAtPath:docs error:NULL];
            WQLLogLine(@"hotdog: Mobile Documents 子项 %lu 个", (unsigned long)kids.count);
            if (wqc_scan_dir(docs, 2, outBM, outBlob)) {
                wqc_release_scope(h);
                [wqc_lock() lock]; gDetail = @"Mobile Documents 子目录"; [wqc_lock() unlock];
                return YES;
            }
            wqc_release_scope(h);
        } else {
            WQLLogLine(@"hotdog: Mobile Documents bootstrap 失败（%@）", err ?: @"无 token");
        }
    } else {
        WQLLogLine(@"hotdog: Mobile Documents 建书签失败");
    }

    // 3) AppGroup 内 "File Provider Storage"（尽力而为）
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSArray *groups = [fm contentsOfDirectoryAtPath:root error:NULL];
    WQLLogLine(@"hotdog: File Provider Storage 扫描：AppGroup 可见 %lu 个", (unsigned long)groups.count);
    for (NSString *child in groups) {
        NSString *storage = [[root stringByAppendingPathComponent:child]
                             stringByAppendingPathComponent:@"File Provider Storage"];
        struct stat st;
        if (lstat(storage.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (wqc_try_path(storage, storage.lastPathComponent, outBM, outBlob)) {
            [wqc_lock() lock]; gDetail = @"File Provider Storage"; [wqc_lock() unlock];
            return YES;
        }
    }

    [wqc_lock() lock];
    gDetail = @"没有可用的 FileProvider 书签：请在调试页点【选载体】，选「我的iPhone」下任意文件夹";
    [wqc_lock() unlock];
    WQLLogLine(@"hotdog: carrier 搜索结束：无可用载体");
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