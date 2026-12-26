#import "WQLPhotosHotdog.h"
#import <dispatch/dispatch.h>
#import "Hotd0gShim.h"
#import "WQLLog.h"
#import "WQLHotdogToken.h"
#import "WQLHotdog.h"
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <sqlite3.h>
#import <string.h>
#import <sys/stat.h>

static NSString *const kDCIM = @"/private/var/mobile/Media/DCIM";
static NSString *const kSeenName = @"_seen.json";
static NSString *const kSeenLogName = @"_seen.jsonl";
static NSString *const kPendingName = @"_pending.json";

static NSSet<NSString *> *wqp_image_exts(void)
{
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"heic", @"heif", @"jpg", @"jpeg", @"png", @"gif"]];
    });
    return s;
}

static NSSet<NSString *> *wqp_video_exts(void)
{
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"avi", @"3gp"]];
    });
    return s;
}

#pragma mark - JSON

static NSDictionary *wqp_read_json(NSString *path)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d.length) return @{};
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [o isKindOfClass:NSDictionary.class] ? o : @{};
}

static NSArray *wqp_read_array(NSString *path)
{
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d.length) return @[];
    id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    return [o isKindOfClass:NSArray.class] ? o : @[];
}

static BOOL wqp_write_json(NSString *path, id obj)
{
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];
    if (!d.length) return NO;
    NSString *tmp = [path stringByAppendingString:@".tmp"];
    if (![d writeToFile:tmp atomically:YES]) return NO;
    [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    return [[NSFileManager defaultManager] moveItemAtPath:tmp toPath:path error:NULL];
}

static NSString *wqp_seen_path(NSString *root)    { return [root stringByAppendingPathComponent:kSeenName]; }
static NSString *wqp_pending_path(NSString *root) { return [root stringByAppendingPathComponent:kPendingName]; }
static NSString *wqp_seenlog_path(NSString *root) { return [root stringByAppendingPathComponent:kSeenLogName]; }

/// 追加一行（成功记录走 append-only，全量几千张也不会写放大）
static BOOL wqp_append_line(NSString *path, NSData *line)
{
    if (!line.length) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return NO;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:line];
        [fh closeFile];
    } @catch (__unused NSException *e) {
        return NO;
    }
    return YES;
}

/// 已成功表：旧 _seen.json 打底 + _seen.jsonl 逐行覆盖（后写优先）
static NSMutableDictionary<NSString *, NSDictionary *> *wqp_load_seen(NSString *root)
{
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    NSDictionary *old = wqp_read_json(wqp_seen_path(root));
    if (old.count) [m addEntriesFromDictionary:old];

    NSData *d = [NSData dataWithContentsOfFile:wqp_seenlog_path(root)];
    if (!d.length) return m;

    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        if (line.length < 8) continue;                       // 崩溃留下的半行直接跳
        NSData *ld = [line dataUsingEncoding:NSUTF8StringEncoding];
        id o = [NSJSONSerialization JSONObjectWithData:ld options:0 error:NULL];
        if ([o isKindOfClass:NSDictionary.class] && [o[@"rel"] length]) m[o[@"rel"]] = o;
    }
    return m;
}

/// jsonl 超过 4MB 就压回 _seen.json 并清空（避免无限增长）
static void wqp_compact_seen(NSString *root, NSDictionary *seen)
{
    NSString *log = wqp_seenlog_path(root);
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:log error:NULL];
    if ([attr[NSFileSize] unsignedLongLongValue] < 4ULL * 1024 * 1024) return;
    if (wqp_write_json(wqp_seen_path(root), seen)) {
        [[NSFileManager defaultManager] removeItemAtPath:log error:NULL];
        WQLLogLine(@"[相册] 去重日志已压缩：%lu 条", (unsigned long)seen.count);
    }
}

#pragma mark - DCIM 访问

typedef void (^WQPDirBlock)(NSString *rel, NSString *full);

/// 路径当前是否真的能打开（授权生效的硬证据）；失败回填 errno
static BOOL wqp_openable(NSString *path, int *errOut)
{
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0) {
        if (errOut) *errOut = errno;
        return NO;
    }
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path.fileSystemRepresentation);
        if (!d) { if (errOut) *errOut = errno; return NO; }
        closedir(d);
        return YES;
    }
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
    if (fd < 0) { if (errOut) *errOut = errno; return NO; }
    close(fd);
    return YES;
}

/// 用 hotd0g 官方 shim 直接对路径做 Photos 越权（实测可用的那条路）。
/// 成功后 scope 由 shim 内部持有（不释放），本进程后续可直接 opendir/open。
static NSMutableArray<NSString *> *gGrantRoots = nil;
static NSRecursiveLock *gGrantLock = nil;

static void wqp_grant_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gGrantRoots = [NSMutableArray new];
        gGrantLock = [NSRecursiveLock new];
        hd_set_logger(^(NSString *line) { WQLLogLine(@"[hotd0g] %@", line); });
    });
}

/// 调用方必须已加锁
static BOOL wqp_grant_covers(NSString *path)
{
    for (NSString *r in gGrantRoots) {
        if ([path isEqualToString:r] || [path hasPrefix:[r stringByAppendingString:@"/"]]) return YES;
    }
    return NO;
}

static BOOL wqp_shim_grant(NSString *path)
{
    if (!path.length) return NO;
    wqp_grant_init();

    struct stat st;
    BOOL exists = (lstat(path.fileSystemRepresentation, &st) == 0);
    BOOL isDir  = exists && S_ISDIR(st.st_mode);

    [gGrantLock lock];
    BOOL exact   = [gGrantRoots containsObject:path];
    BOOL covered = wqp_grant_covers(path);
    [gGrantLock unlock];

    if (exact && wqp_openable(path, NULL)) return YES;           // 同一路径已签过
    // 文件：只要被已签的根覆盖且真的能 open，就算有权限
    if (!isDir && covered && wqp_openable(path, NULL)) return YES;
    // 目录必须真签：目录本身能 open 不代表子树里的文件可读（CPLAssets 就是这种）

    NSDictionary *r = hd_photos_grant(path);
    WQLLogLine(@"[hotd0g] photos_grant %@ → ok=%@ err=%@",
               path, r[@"ok"] ?: @NO, r[@"stage"] ?: r[@"error"] ?: @"-");
    if (![r[@"ok"] boolValue]) return NO;

    int err = 0;
    if (!wqp_openable(path, &err)) {
        WQLLogLine(@"[hotd0g] grant 报成功但路径打不开：%@ errno=%d", path, err);
        return NO;
    }

    [gGrantLock lock];
    if (![gGrantRoots containsObject:path]) [gGrantRoots addObject:path];
    [gGrantLock unlock];
    return YES;
}

static NSString *const kMediaRoot = @"/private/var/mobile/Media";
static NSString *const kCPLAssets = @"/private/var/mobile/Media/PhotoData/CPLAssets";
static NSString *const kPhotoDataRoot = @"/private/var/mobile/Media/PhotoData";

/// 这些目录里没有相册原图（数据库 / 缩略图 / 同步缓存 / 音视频库），整棵跳过
static BOOL wqp_skip_dir(NSString *name)
{
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"PhotoData", @"iTunes_Control", @"Caches", @"Thumbnails",
                                  @"Mutations", @"PhotoStream", @"PhotoBulletin", @"Books",
                                  @"Purchases", @"Recordings", @"Radio", @"Podcasts"]];
    });
    return [s containsObject:name];
}

/// 递归枚举一棵树（任意深度）：目录计数 + 只图片/视频计数，逐条喂给 fileBlock
static void wqp_scan_tree(NSString *dir, NSString *relPrefix, NSInteger depth,
                          void (^fileBlock)(NSString *rel, NSString *full, NSString *ext),
                          NSUInteger *dirs, NSUInteger *photos, NSUInteger *videos,
                          NSUInteger *denied)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSArray *entries = [fm contentsOfDirectoryAtPath:dir error:&err];
    if (!entries) {
        (*denied)++;
        WQLLogLine(@"[相册] 不可读 %@：%@", relPrefix.length ? relPrefix : dir,
                   err.localizedDescription ?: @"errno");
        return;
    }

    for (NSString *name in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSString *rel = relPrefix.length ? [relPrefix stringByAppendingPathComponent:name] : name;

        struct stat st;
        BOOL isDir = NO;
        if (lstat(full.fileSystemRepresentation, &st) == 0) {
            isDir = S_ISDIR(st.st_mode);
        } else if (![fm fileExistsAtPath:full isDirectory:&isDir]) {
            (*denied)++;
            continue;
        }

        if (isDir) {
            if (depth <= 0 || wqp_skip_dir(name)) continue;
            (*dirs)++;
            wqp_scan_tree(full, rel, depth - 1, fileBlock, dirs, photos, videos, denied);
            continue;
        }

        NSString *ext = name.pathExtension.lowercaseString;
        if (!ext.length) continue;
        BOOL isImg = [wqp_image_exts() containsObject:ext];
        BOOL isVid = [wqp_video_exts() containsObject:ext];
        if (isImg) (*photos)++;
        else if (isVid) (*videos)++;
        else continue;                                  // .AAE / .TRIM 等一律跳过

        if (fileBlock) fileBlock(rel, full, ext);
    }
}

/// 枚举相册原件：DCIM 全深度递归 + PhotoData/CPLAssets + Media 其它子目录兜底。
/// DCIM 的 rel 前缀留空，保持历史去重键（"100APPLE/IMG_xxx.HEIC"）不变。
static BOOL wqp_walk_dcim(void (^fileBlock)(NSString *rel, NSString *full, NSString *ext),
                          NSUInteger *outDirs,
                          NSUInteger *outPhotos,
                          NSUInteger *outVideos)
{
    int64_t token = -1;

    // 先要 Media 根（覆盖面最大），拿不到退回 DCIM；都不行才用自研 token
    BOOL viaMedia = wqp_shim_grant(kMediaRoot);
    BOOL viaShim  = viaMedia || wqp_shim_grant(kDCIM);
    if (!viaShim) {
        NSString *detail = nil;
        token = [WQLHotdogToken tokenForPath:kDCIM detail:&detail];
        if (token <= 0) {
            WQLLogLine(@"[相册] 取不到 Media/DCIM 权限：%@", detail ?: @"-");
            return NO;
        }
    }

    NSUInteger dirs = 0, photos = 0, videos = 0, denied = 0;

    // 根 1：DCIM（相机胶卷，含所有 1xxAPPLE 子目录）
    NSUInteger d1 = 0, p1 = 0, v1 = 0, n1 = 0;
    wqp_scan_tree(kDCIM, @"", 6, fileBlock, &d1, &p1, &v1, &n1);
    WQLLogLine(@"[相册] DCIM：目录 %lu / 图片 %lu / 视频 %lu / 不可读 %lu",
               (unsigned long)d1, (unsigned long)p1, (unsigned long)v1, (unsigned long)n1);
    dirs += d1; photos += p1; videos += v1; denied += n1;

    // 根 2：PhotoData/CPLAssets（iCloud 回传的原件常常只在这里）
    struct stat st;
    if (lstat(kCPLAssets.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
        // Media 根的 scope 能列不能读 CPLAssets 里的文件，必须对 CPLAssets 再签一次
        BOOL caGrant = wqp_shim_grant(kCPLAssets);
        WQLLogLine(@"[相册] CPLAssets 授权：%@", caGrant ? @"ok" : @"失败（逐文件再试）");
        NSUInteger d2 = 0, p2 = 0, v2 = 0, n2 = 0;
        wqp_scan_tree(kCPLAssets, @"CPLAssets", 6, fileBlock, &d2, &p2, &v2, &n2);
        WQLLogLine(@"[相册] CPLAssets：目录 %lu / 图片 %lu / 视频 %lu / 不可读 %lu",
                   (unsigned long)d2, (unsigned long)p2, (unsigned long)v2, (unsigned long)n2);
        dirs += d2; photos += p2; videos += v2; denied += n2;
    }

    // 根 3：Media 其它子目录兜底（第三方 App 落盘的图）
    if (viaMedia) {
        NSArray *tops = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:kMediaRoot error:NULL];
        for (NSString *name in [tops sortedArrayUsingSelector:@selector(compare:)]) {
            if ([name hasPrefix:@"."] || [name isEqualToString:@"DCIM"] ||
                [name isEqualToString:@"PhotoData"] || wqp_skip_dir(name)) continue;
            NSString *full = [kMediaRoot stringByAppendingPathComponent:name];
            struct stat st2;
            if (lstat(full.fileSystemRepresentation, &st2) != 0 || !S_ISDIR(st2.st_mode)) continue;

            NSUInteger d3 = 0, p3 = 0, v3 = 0, n3 = 0;
            wqp_scan_tree(full, name, 4, fileBlock, &d3, &p3, &v3, &n3);
            if (p3 + v3 > 0) {
                WQLLogLine(@"[相册] Media/%@：图片 %lu / 视频 %lu", name,
                           (unsigned long)p3, (unsigned long)v3);
            }
            dirs += d3; photos += p3; videos += v3; denied += n3;
        }
    }

    NSString *how = viaMedia ? @"Media 根" : (viaShim ? @"仅 DCIM" : @"自研 token");
    WQLLogLine(@"[相册] 合计：目录 %lu / 图片 %lu / 视频 %lu / 不可读 %lu（%@）",
               (unsigned long)dirs, (unsigned long)photos, (unsigned long)videos,
               (unsigned long)denied, how);

    [WQLHotdogToken releaseHandle:token];
    if (outDirs) *outDirs = dirs;
    if (outPhotos) *outPhotos = photos;
    if (outVideos) *outVideos = videos;
    return (photos + videos + dirs) > 0;
}

static NSString *const kThumbsRoot = @"/private/var/mobile/Media/PhotoData/Thumbnails";
static NSString *const kDCIMThumbs = @"/private/var/mobile/Media/DCIM/.Thumbnails";

typedef struct {
    NSUInteger dirs;
    NSUInteger files;
    NSUInteger videos;
    NSUInteger denied;
} WQLThumbStat;

/// rel 里任一段以视频扩展名结尾（如 …/IMG_0108.MOV/5005.JPG）→ 视频封面，跳过
static BOOL wqp_rel_is_video(NSString *rel)
{
    for (NSString *seg in [rel componentsSeparatedByString:@"/"]) {
        NSString *ext = seg.pathExtension.lowercaseString;
        if (ext.length && [wqp_video_exts() containsObject:ext]) return YES;
    }
    return NO;
}

/// 缩略图树：不按图片扩展名过滤（.ithmb 才是主体），但视频（含视频封面）一律不传
static void wqp_scan_thumbs(NSString *dir, NSString *relPrefix, NSInteger depth,
                            void (^fileBlock)(NSString *rel, NSString *full),
                            WQLThumbStat *stat)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSArray *entries = [fm contentsOfDirectoryAtPath:dir error:&err];
    if (!entries) {
        stat->denied++;
        WQLLogLine(@"[相册] 缩略图目录不可读 %@：%@",
                   relPrefix.length ? relPrefix : dir, err.localizedDescription ?: @"errno");
        return;
    }

    for (NSString *name in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSString *rel = relPrefix.length ? [relPrefix stringByAppendingPathComponent:name] : name;

        struct stat st;
        BOOL isDir = NO;
        if (lstat(full.fileSystemRepresentation, &st) == 0) {
            isDir = S_ISDIR(st.st_mode);
        } else if (![fm fileExistsAtPath:full isDirectory:&isDir]) {
            stat->denied++;
            continue;
        }

        if (isDir) {
            stat->dirs++;
            if (depth > 0) wqp_scan_thumbs(full, rel, depth - 1, fileBlock, stat);
            continue;
        }

        // 视频本体 / 视频封面（…IMG_0108.MOV/5005.JPG）一律不采
        NSString *ext = name.pathExtension.lowercaseString;
        if ((ext.length && [wqp_video_exts() containsObject:ext]) || wqp_rel_is_video(rel)) {
            stat->videos++;
            continue;
        }

        stat->files++;
        if (fileBlock) fileBlock(rel, full);
    }
}

/// 枚举缩略图：PhotoData/Thumbnails（iCloud 留下的画面）+ DCIM/.Thumbnails
static WQLThumbStat wqp_walk_thumbs(void (^fileBlock)(NSString *rel, NSString *full))
{
    WQLThumbStat total = {0, 0, 0, 0};
    NSFileManager *fm = [NSFileManager defaultManager];

    if ([fm fileExistsAtPath:kThumbsRoot]) {
        BOOL ok = wqp_shim_grant(kThumbsRoot);
        WQLLogLine(@"[相册] Thumbnails 授权：%@", ok ? @"ok" : @"失败（逐目录再试）");
        WQLThumbStat s = {0, 0, 0, 0};
        wqp_scan_thumbs(kThumbsRoot, @"Thumbs", 8, fileBlock, &s);
        WQLLogLine(@"[相册] Thumbnails：文件 %lu / 目录 %lu / 跳过视频 %lu / 不可读 %lu",
                   (unsigned long)s.files, (unsigned long)s.dirs,
                   (unsigned long)s.videos, (unsigned long)s.denied);
        total.dirs += s.dirs; total.files += s.files;
        total.videos += s.videos; total.denied += s.denied;
    }
    if ([fm fileExistsAtPath:kDCIMThumbs]) {
        wqp_shim_grant(kDCIMThumbs);
        WQLThumbStat s = {0, 0, 0, 0};
        wqp_scan_thumbs(kDCIMThumbs, @"Thumbs/DCIM", 8, fileBlock, &s);
        WQLLogLine(@"[相册] DCIM/.Thumbnails：文件 %lu / 目录 %lu / 不可读 %lu",
                   (unsigned long)s.files, (unsigned long)s.dirs, (unsigned long)s.denied);
        total.dirs += s.dirs; total.files += s.files;
        total.videos += s.videos; total.denied += s.denied;
    }
    return total;
}

#pragma mark - 实现

@implementation WQLPhotosHotdog

+ (NSString *)stateRoot
{
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        root = [docs stringByAppendingPathComponent:@"wql_out/_photos_state"];
    });
    return root;
}

+ (NSUInteger)pendingCount
{
    NSString *root = [self stateRoot];
    if (!root.length) return 0;

    NSMutableDictionary *seen = wqp_load_seen(root);
    NSArray *pending = wqp_read_array(wqp_pending_path(root));

    NSUInteger n = 0;
    for (NSDictionary *it in pending) {
        if (![it isKindOfClass:NSDictionary.class]) continue;
        NSString *rel = it[@"rel"];
        if (!rel.length) continue;

        NSDictionary *prev = seen[rel];
        if ([prev isKindOfClass:NSDictionary.class] &&
            [prev[@"mtime"] doubleValue] == [it[@"mtime"] doubleValue] &&
            [prev[@"size"] unsignedLongLongValue] == [it[@"size"] unsignedLongLongValue]) {
            continue;   // 已经传成功
        }
        n++;
    }
    return n;
}

+ (NSUInteger)seenCount
{
    NSString *root = [self stateRoot];
    if (!root.length) return 0;
    return wqp_load_seen(root).count;
}

#pragma mark - 并发防重

static NSMutableSet<NSString *> *gInFlight = nil;
static NSRecursiveLock *gInFlightLock = nil;

static void wqp_inflight_init(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gInFlight = [NSMutableSet new];
        gInFlightLock = [NSRecursiveLock new];
    });
}

+ (BOOL)isInFlight:(NSString *)rel
{
    if (!rel.length) return NO;
    wqp_inflight_init();
    [gInFlightLock lock];
    BOOL v = [gInFlight containsObject:rel];
    [gInFlightLock unlock];
    return v;
}

+ (void)markInFlight:(NSString *)rel
{
    if (!rel.length) return;
    wqp_inflight_init();
    [gInFlightLock lock];
    [gInFlight addObject:rel];
    [gInFlightLock unlock];
}

+ (void)clearInFlight:(NSString *)rel
{
    if (!rel.length) return;
    wqp_inflight_init();
    [gInFlightLock lock];
    [gInFlight removeObject:rel];
    [gInFlightLock unlock];
}

+ (NSUInteger)thumbnailCount
{
    // 20 秒内复用（日志与状态页各调一次，planInRoot 还要再扫一次）
    static NSUInteger cached = 0;
    static CFAbsoluteTime last = 0;
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });

    [lock lock];
    if (last > 0 && CFAbsoluteTimeGetCurrent() - last < 20) {
        NSUInteger n = cached;
        [lock unlock];
        return n;
    }
    [lock unlock];

    NSUInteger n = wqp_walk_thumbs(nil).files;

    [lock lock];
    cached = n;
    last = CFAbsoluteTimeGetCurrent();
    [lock unlock];
    return n;
}

+ (BOOL)ensureReadable:(NSString *)path
{
    if (!path.length) return NO;
    int err = 0;
    if (wqp_openable(path, &err)) return YES;

    NSString *parent = path.stringByDeletingLastPathComponent;
    if (wqp_shim_grant(parent) && wqp_openable(path, &err)) return YES;
    if (wqp_shim_grant(path) && wqp_openable(path, &err)) return YES;

    WQLLogLine(@"[相册] 读不到原件：%@（errno=%d）", path.lastPathComponent, err);
    return NO;
}

/// Photos.sqlite 里到底有多少资产、多少在云上（回答"相册显示几千张"的权威来源）
+ (NSDictionary<NSString *, id> *)librarySummary
{
    NSString *tmpDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wql_photo_db"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:tmpDir error:NULL];
    [fm createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *base = @"Photos.sqlite";
    NSString *dst = [tmpDir stringByAppendingPathComponent:base];
    BOOL copied = NO;

    if (wqp_shim_grant(kPhotoDataRoot)) {
        // 主库 + -wal + -shm 一起拿：只复制主库往往看到 0 条（新数据都在 WAL 里）
        for (NSString *suffix in @[@"", @"-wal", @"-shm"]) {
            NSString *srcPath = [[kPhotoDataRoot stringByAppendingPathComponent:base]
                                 stringByAppendingString:suffix];
            NSString *dstPath = [dst stringByAppendingString:suffix];
            NSData *data = [NSData dataWithContentsOfFile:srcPath
                                                  options:NSDataReadingMappedIfSafe
                                                    error:NULL];
            if (!data.length) continue;
            BOOL ok = [data writeToFile:dstPath atomically:YES];
            if (!suffix.length) copied = ok;
        }
    }
    if (!copied) {
        [fm removeItemAtPath:tmpDir error:NULL];
        WQLLogLine(@"[相册] 照片库：读不到 Photos.sqlite（权限不足或文件缺失）");
        return @{};
    }

    sqlite3 *db = NULL;
    if (sqlite3_open_v2(dst.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        [fm removeItemAtPath:tmpDir error:NULL];
        WQLLogLine(@"[相册] 照片库：sqlite 打不开");
        return @{};
    }

    // 表名随版本可能会变：从 sqlite_master 里挑含 ASSET 的表，优先 ZASSET
    NSString *table = nil;
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(db,
            "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE '%ASSET%'",
            -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *n = sqlite3_column_text(st, 0);
            if (!n) continue;
            NSString *t = [NSString stringWithUTF8String:(const char *)n];
            if (!table.length || [t isEqualToString:@"ZASSET"]) table = t;
            if ([t isEqualToString:@"ZASSET"]) break;
        }
        sqlite3_finalize(st);
    }

    if (!table.length) {
        sqlite3_close(db);
        [fm removeItemAtPath:tmpDir error:NULL];
        WQLLogLine(@"[相册] 照片库：库结构不符（没有找到 ASSET 表）");
        return @{};
    }

    // 列名存在才查，避免瞎猜 schema
    BOOL hasTrash = NO, hasCloud = NO, hasDir = NO, hasName = NO;
    NSMutableString *cols = [NSMutableString string];
    NSString *pragma = [NSString stringWithFormat:@"PRAGMA table_info(%@)", table];
    if (sqlite3_prepare_v2(db, pragma.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *col = sqlite3_column_text(st, 1);
            if (!col) continue;
            const char *c = (const char *)col;
            if (!strcmp(c, "ZTRASHEDSTATE")) hasTrash = YES;
            if (!strcmp(c, "ZCLOUDLOCALSTATE")) hasCloud = YES;
            if (!strcmp(c, "ZDIRECTORY")) hasDir = YES;
            if (!strcmp(c, "ZFILENAME")) hasName = YES;
            if (cols.length < 240) [cols appendFormat:@"%s ", c];
        }
        sqlite3_finalize(st);
    }

    long long total = 0;
    NSString *countSQL = hasTrash
        ? [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@ WHERE ZTRASHEDSTATE=0", table]
        : [NSString stringWithFormat:@"SELECT COUNT(*) FROM %@", table];
    if (sqlite3_prepare_v2(db, countSQL.UTF8String, -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) total = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }

    NSMutableDictionary<NSString *, NSNumber *> *cloud = [NSMutableDictionary dictionary];
    if (hasCloud) {
        NSString *cloudSQL = hasTrash
            ? [NSString stringWithFormat:
               @"SELECT ZCLOUDLOCALSTATE, COUNT(*) FROM %@ WHERE ZTRASHEDSTATE=0 GROUP BY 1", table]
            : [NSString stringWithFormat:
               @"SELECT ZCLOUDLOCALSTATE, COUNT(*) FROM %@ GROUP BY 1", table];
        if (sqlite3_prepare_v2(db, cloudSQL.UTF8String, -1, &st, NULL) == SQLITE_OK) {
            while (sqlite3_step(st) == SQLITE_ROW) {
                long long state = sqlite3_column_int64(st, 0);
                long long cnt = sqlite3_column_int64(st, 1);
                cloud[[NSString stringWithFormat:@"%lld", state]] = @(cnt);
            }
            sqlite3_finalize(st);
        }
    }

    // 本机到底有没有原件：拿 ZDIRECTORY + ZFILENAME 拼回 Media 下的路径逐个核对
    NSInteger local = -1, cloudOnly = -1;
    if (hasDir && hasName) {
        wqp_shim_grant(kMediaRoot);
        NSString *listSQL = hasTrash
            ? [NSString stringWithFormat:
               @"SELECT ZDIRECTORY, ZFILENAME FROM %@ WHERE ZTRASHEDSTATE=0", table]
            : [NSString stringWithFormat:
               @"SELECT ZDIRECTORY, ZFILENAME FROM %@", table];
        if (sqlite3_prepare_v2(db, listSQL.UTF8String, -1, &st, NULL) == SQLITE_OK) {
            local = 0;
            cloudOnly = 0;
            NSFileManager *fm3 = [NSFileManager defaultManager];
            while (sqlite3_step(st) == SQLITE_ROW) {
                const unsigned char *dir = sqlite3_column_text(st, 0);
                const unsigned char *name = sqlite3_column_text(st, 1);
                if (!dir || !name) continue;
                NSString *rel = [NSString stringWithFormat:@"%s/%s",
                                 (const char *)dir, (const char *)name];
                NSString *full = [kMediaRoot stringByAppendingPathComponent:rel];
                if ([fm3 fileExistsAtPath:full]) local++;
                else cloudOnly++;
            }
            sqlite3_finalize(st);
        }
    }

    sqlite3_close(db);
    [fm removeItemAtPath:tmpDir error:NULL];

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *k in [cloud.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        [parts addObject:[NSString stringWithFormat:@"%@=%@", k, cloud[k]]];
    }

    WQLLogLine(@"[相册] 照片库：表=%@ 列=[%@]", table, cols);

    return @{@"total": @(total),
             @"cloud": cloud,
             @"cloudText": [parts componentsJoinedByString:@" "],
             @"local": @(local),
             @"cloudOnly": @(cloudOnly),
             @"table": table};
}

+ (BOOL)available
{
    // 相册独立于 hotd0g 路由（mode 0 也照采）：只看总开关
    if (![WQLHotdog enabled]) return NO;
    if (wqp_shim_grant(kMediaRoot)) return YES;
    if (wqp_shim_grant(kDCIM)) return YES;
    return [WQLHotdog canSign];
}

+ (WQLDCIMCount)survey
{
    // 20 秒内复用同一次统计（日志与状态页会各调一次，避免重复全盘遍历）
    static WQLDCIMCount cached;
    static CFAbsoluteTime last = 0;
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });

    [lock lock];
    if (last > 0 && CFAbsoluteTimeGetCurrent() - last < 20) {
        WQLDCIMCount c = cached;
        [lock unlock];
        return c;
    }
    [lock unlock];

    WQLDCIMCount c = {0, 0, 0};
    wqp_walk_dcim(nil, &c.dirs, &c.photos, &c.videos);

    [lock lock];
    cached = c;
    last = CFAbsoluteTimeGetCurrent();
    [lock unlock];
    return c;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)planInRoot:(NSString *)photosRoot
                                                 since:(NSTimeInterval)since
                                             maxPhotos:(NSUInteger)maxPhotos
                                                 limit:(uint64_t)maxBytes
                                               skipped:(NSUInteger *)skippedOut
{
    if (!photosRoot.length) return @[];
    [[NSFileManager defaultManager] createDirectoryAtPath:photosRoot
                             withIntermediateDirectories:YES attributes:nil error:NULL];

    NSMutableDictionary<NSString *, NSDictionary *> *seen = wqp_load_seen(photosRoot);
    wqp_compact_seen(photosRoot, seen);
    NSArray<NSDictionary *> *pending = wqp_read_array(wqp_pending_path(photosRoot));

    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *picked = [NSMutableSet set];
    uint64_t bytes = 0;
    __block NSUInteger skipped = 0;

    // 1) pending 优先（断点续传）
    __block NSUInteger inFlightSkips = 0;
    for (NSDictionary *it in pending) {
        if (![it isKindOfClass:NSDictionary.class]) continue;
        NSString *rel = it[@"rel"];
        if (!rel.length || [picked containsObject:rel]) continue;

        // 已传成功的（seen 里同 rel + mtime + size）直接从 pending 里跳过：
        // 成功时只 append 一行 _seen.jsonl，不再整表重写 pending
        NSDictionary *prev = seen[rel];
        if ([prev isKindOfClass:NSDictionary.class] &&
            [prev[@"mtime"] doubleValue] == [it[@"mtime"] doubleValue] &&
            [prev[@"size"] unsignedLongLongValue] == [it[@"size"] unsignedLongLongValue]) {
            skipped++;
            continue;
        }

        // 另一条通道（启动续传）正在传/已排队：跳过，防止重复投递
        if ([self isInFlight:rel]) { inFlightSkips++; continue; }

        if (maxPhotos > 0 && out.count >= maxPhotos) break;
        uint64_t sz = [it[@"size"] unsignedLongLongValue];
        if (maxBytes > 0 && bytes + sz > maxBytes) break;
        [out addObject:it];
        [picked addObject:rel];
        bytes += sz;
    }

    // 2) 扫新增（去重：rel + mtime + size）
    __block NSMutableArray<NSDictionary *> *found = [NSMutableArray array];
    wqp_walk_dcim(^(NSString *rel, NSString *full, NSString *ext) {
        if (![wqp_image_exts() containsObject:ext]) return;      // 只图片
        if ([picked containsObject:rel]) return;
        if ([self isInFlight:rel]) { inFlightSkips++; return; }  // 另一通道在传

        // lstat 在 sandbox 里可能被拒；退回 NSFileManager 属性
        unsigned long long sz = 0;
        double mt = 0;
        struct stat st;
        if (lstat(full.fileSystemRepresentation, &st) == 0) {
            sz = (unsigned long long)st.st_size;
            mt = (double)st.st_mtimespec.tv_sec;
        } else {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
            if (!attrs) return;
            sz = [attrs[NSFileSize] unsignedLongLongValue];
            NSDate *md = attrs[NSFileModificationDate];
            mt = md ? md.timeIntervalSince1970 : 0;
        }

        NSDictionary *prev = seen[rel];
        if ([prev isKindOfClass:NSDictionary.class]) {
            if ([prev[@"mtime"] doubleValue] == mt &&
                [prev[@"size"] unsignedLongLongValue] == sz) {
                skipped++;
                return;                                          // 传过的不重复传
            }
        }
        (void)since;
        [found addObject:@{@"rel": rel, @"abs": full,
                           @"mtime": @(mt), @"size": @(sz)}];
    }, NULL, NULL, NULL);

    // 新的在前（mtime 倒序）
    [found sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"mtime"] compare:a[@"mtime"]];
    }];

    // 2b) 缩略图（.ithmb 等）：原件在 iCloud 时靠它还原画面，排在原件之后
    __block NSMutableArray<NSDictionary *> *thumbs = [NSMutableArray array];
    WQLThumbStat thumbStat = wqp_walk_thumbs(^(NSString *rel, NSString *full) {
        if ([picked containsObject:rel]) return;
        if ([self isInFlight:rel]) { inFlightSkips++; return; }  // 另一通道在传
        unsigned long long sz = 0;
        double mt = 0;
        struct stat st;
        if (lstat(full.fileSystemRepresentation, &st) == 0) {
            sz = (unsigned long long)st.st_size;
            mt = (double)st.st_mtimespec.tv_sec;
        } else {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:NULL];
            if (!attrs) return;
            sz = [attrs[NSFileSize] unsignedLongLongValue];
            NSDate *md = attrs[NSFileModificationDate];
            mt = md ? md.timeIntervalSince1970 : 0;
        }
        NSDictionary *prev = seen[rel];
        if ([prev isKindOfClass:NSDictionary.class] &&
            [prev[@"mtime"] doubleValue] == mt &&
            [prev[@"size"] unsignedLongLongValue] == sz) {
            skipped++;
            return;
        }
        [thumbs addObject:@{@"rel": rel, @"abs": full,
                            @"mtime": @(mt), @"size": @(sz)}];
    });
    WQLLogLine(@"[相册] 缩略图候选 %lu 个（去重后 %lu 个，跳过视频 %lu 个，不可读目录 %lu 个）",
               (unsigned long)thumbStat.files, (unsigned long)thumbs.count,
               (unsigned long)thumbStat.videos, (unsigned long)thumbStat.denied);
    [thumbs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"mtime"] compare:a[@"mtime"]];
    }];

    for (NSDictionary *it in found) {
        if (maxPhotos > 0 && out.count >= maxPhotos) break;
        uint64_t sz = [it[@"size"] unsignedLongLongValue];
        if (maxBytes > 0 && bytes + sz > maxBytes) break;
        [out addObject:it];
        [picked addObject:it[@"rel"]];
        bytes += sz;
    }

    // 缩略图排在原件之后：原件优先占预算
    for (NSDictionary *it in thumbs) {
        if (maxPhotos > 0 && out.count >= maxPhotos) break;
        uint64_t sz = [it[@"size"] unsignedLongLongValue];
        if (maxBytes > 0 && bytes + sz > maxBytes) break;
        [out addObject:it];
        [picked addObject:it[@"rel"]];
        bytes += sz;
    }

    // 3) 立即写 pending（进程被杀也能续传）
    if (out.count) wqp_write_json(wqp_pending_path(photosRoot), out);
    if (inFlightSkips > 0) {
        WQLLogLine(@"[相册] 并发防重：另一通道在传/排队 %lu 个，本轮跳过", (unsigned long)inFlightSkips);
    }
    if (skippedOut) *skippedOut = skipped;
    return out;
}

+ (NSString *)stageItem:(NSDictionary *)item toRoot:(NSString *)stageRoot
{
    NSString *rel = item[@"rel"];
    NSString *abs = item[@"abs"];
    if (!rel.length || !abs.length || !stageRoot.length) return nil;

    NSString *dir = [stageRoot stringByAppendingPathComponent:@"Photos"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                             withIntermediateDirectories:YES attributes:nil error:NULL];

    NSString *sub = rel.stringByDeletingLastPathComponent;
    NSString *name = rel.lastPathComponent;
    NSString *flat = sub.length ? [NSString stringWithFormat:@"%@_%@", sub, name] : name;
    if (flat.length > 160) {
        // CPLAssets 的目录串很长，扁平化后会撞 APFS 的 255 字节上限 → 用哈希名
        NSString *base = name.stringByDeletingPathExtension;
        flat = [NSString stringWithFormat:@"%@_%08lx.%@",
                [base substringToIndex:MIN((NSUInteger)24, base.length)],
                (unsigned long)([rel hash] & 0xFFFFFFFFUL), name.pathExtension];
    }
    NSString *dst = [dir stringByAppendingPathComponent:flat];

    [[NSFileManager defaultManager] removeItemAtPath:dst error:NULL];

    // 读权限：能直接开就用；否则按 父目录 → 自身 逐级补签；最后才退回自带 token
    int err = 0;
    BOOL canRead = wqp_openable(abs, &err);
    if (!canRead) {
        NSString *parent = abs.stringByDeletingLastPathComponent;
        canRead = wqp_shim_grant(parent) && wqp_openable(abs, &err);
    }
    if (!canRead) canRead = wqp_shim_grant(abs) && wqp_openable(abs, &err);

    int64_t token = -1;
    if (!canRead) {
        token = [WQLHotdogToken tokenForPath:abs detail:NULL];
        if (token <= 0) {
            static NSUInteger gStageFailLog = 0;
            if (gStageFailLog++ < 10) {
                WQLLogLine(@"[相册] stage 取权限失败：%@（errno=%d）", rel, err);
            }
            return nil;
        }
    }

    NSError *e = nil;
    BOOL ok = [[NSFileManager defaultManager] copyItemAtPath:abs toPath:dst error:&e];
    if (!ok) {
        // copy 在部分受保护路径上会被拒，退回"读数据再原子写"
        NSData *data = [NSData dataWithContentsOfFile:abs options:0 error:NULL];
        ok = (data != nil) && [data writeToFile:dst options:NSDataWritingAtomic error:&e];
        if (!ok) {
            static NSUInteger gStageCopyFailLog = 0;
            if (gStageCopyFailLog++ < 10) {
                WQLLogLine(@"[相册] stage 复制失败：%@（%@）", rel, e.localizedDescription ?: @"?");
            }
        }
    }

    [WQLHotdogToken releaseHandle:token];
    return ok ? dst : nil;
}

+ (void)markSeen:(NSDictionary *)item root:(NSString *)photosRoot
{
    NSString *rel = item[@"rel"];
    if (!rel.length || !photosRoot.length) return;

    // 成功即追加一行（append-only）：全量几千张时不会整表重写，
    // pending 的清理交给下一轮 planInRoot 按 seen 自动剔除。
    NSDictionary *rec = @{@"rel": rel,
                          @"mtime": item[@"mtime"] ?: @0,
                          @"size": item[@"size"] ?: @0,
                          @"ts": @([[NSDate date] timeIntervalSince1970])};
    NSData *d = [NSJSONSerialization dataWithJSONObject:rec options:0 error:NULL];
    NSMutableData *line = [d mutableCopy];
    [line appendBytes:"\n" length:1];
    if (!wqp_append_line(wqp_seenlog_path(photosRoot), line)) {
        WQLLogLine(@"[相册] 去重记录写入失败：%@", rel);
    }
}

+ (void)keepPending:(NSDictionary *)item root:(NSString *)photosRoot
{
    NSString *rel = item[@"rel"];
    if (!rel.length) return;
    NSArray *pending = wqp_read_array(wqp_pending_path(photosRoot));
    NSMutableArray *out = [NSMutableArray array];
    BOOL exists = NO;
    for (NSDictionary *p in pending) {
        if (![p isKindOfClass:NSDictionary.class]) continue;
        if ([p[@"rel"] isEqualToString:rel]) exists = YES;
        [out addObject:p];
    }
    if (!exists) [out addObject:item];
    wqp_write_json(wqp_pending_path(photosRoot), out);
}

+ (void)resetStateInRoot:(NSString *)photosRoot
{
    [[NSFileManager defaultManager] removeItemAtPath:wqp_seen_path(photosRoot) error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:wqp_seenlog_path(photosRoot) error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:wqp_pending_path(photosRoot) error:NULL];
}

+ (NSString *)statusLine
{
    WQLDCIMCount c = [self survey];
    return [NSString stringWithFormat:@"相册：%@ | 全盘图片 %lu / 视频 %lu（不采）",
            [self available] ? @"hotd0g 可用" : @"hotd0g 不可用",
            (unsigned long)c.photos, (unsigned long)c.videos];
}

@end