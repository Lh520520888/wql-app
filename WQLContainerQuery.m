#import "WQLContainerQuery.h"
#import <dlfcn.h>

typedef void *(*wql_cq_create_fn)(void);
typedef void (*wql_cq_set_u64_fn)(void *query, uint64_t value);
typedef void (*wql_cq_set_ids_fn)(void *query, CFArrayRef identifiers);
typedef void (*wql_cq_iterate_fn)(void *query, bool (^callback)(void *object));
typedef void (*wql_cq_free_fn)(void *query);
typedef const char *(*wql_co_path_fn)(void *object);
typedef const char *(*wql_co_id_fn)(void *object);

static NSString * const kDataAppPrefix = @"/Containers/Data/Application/";
static NSString * const kPluginPrefix = @"/Containers/Data/PluginKitPlugin/";
static NSString * const kGroupPrefix = @"/Containers/Shared/AppGroup/";

/// 规范成 /private/var/... 且去掉尾斜杠；不是容器路径时返回 nil
static NSString *WQLNormalizeQueryPath(NSString *raw) {
    if (!raw.length) return nil;
    NSString *p = raw;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    while (p.length > 1 && [p hasSuffix:@"/"]) p = [p substringToIndex:p.length - 1];
    if (p.length < 40) return nil;
    if (!([p containsString:kDataAppPrefix] ||
          [p containsString:kPluginPrefix] ||
          [p containsString:kGroupPrefix])) return nil;

    // 最后一段必须是 8-4-4-4-12 的 UUID（不区分大小写）
    NSString *uuid = p.lastPathComponent;
    if (uuid.length != 36) return nil;
    for (NSUInteger i = 0; i < 36; i++) {
        unichar c = [uuid characterAtIndex:i];
        BOOL dashSlot = (i == 8 || i == 13 || i == 18 || i == 23);
        if (dashSlot) {
            if (c != '-') return nil;
        } else if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                     (c >= 'A' && c <= 'F'))) {
            return nil;
        }
    }
    return p;
}

@implementation WQLContainerQuery

+ (instancetype)shared {
    static WQLContainerQuery *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [WQLContainerQuery new]; });
    return s;
}

- (NSDictionary<NSString *, NSString *> *)containerMapWithSummary:
    (NSString *_Nullable *_Nullable)summary {
    static void *lib;
    static wql_cq_create_fn create;
    static wql_cq_set_u64_fn setClass;
    static wql_cq_iterate_fn iterate;
    static wql_cq_free_fn freeQuery;
    static wql_co_path_fn getPath;
    static wql_co_id_fn getIdentifier;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
        lib = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!lib) return;
        create = (wql_cq_create_fn)dlsym(lib, "container_query_create");
        setClass = (wql_cq_set_u64_fn)dlsym(lib, "container_query_set_class");
        iterate = (wql_cq_iterate_fn)dlsym(lib, "container_query_iterate_results_sync");
        freeQuery = (wql_cq_free_fn)dlsym(lib, "container_query_free");
        getPath = (wql_co_path_fn)dlsym(lib, "container_object_get_path");
        getIdentifier = (wql_co_id_fn)dlsym(lib, "container_object_get_identifier");
        if (!getIdentifier) {
            getIdentifier = (wql_co_id_fn)dlsym(lib, "container_result_get_identifier");
        }
    });

    if (!lib || !create || !setClass || !iterate || !freeQuery || !getPath) {
        if (summary) *summary = @"containermanagerd 接口不可用";
        return nil;
    }

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    __block NSUInteger apps = 0, groups = 0, plugins = 0;

    for (uint64_t cls = 0; cls <= 14; cls++) {
        void *query = create();
        if (!query) continue;

        setClass(query, cls);
        @try {
            iterate(query, ^bool(void *object) {
                if (!object) return true;
                const char *cp = getPath(object);
                if (!cp || !cp[0]) return true;

                NSString *p = WQLNormalizeQueryPath([NSString stringWithUTF8String:cp]);
                if (!p.length) return true;

                if ([p containsString:@"/Data/Application/"]) apps++;
                else if ([p containsString:@"/Shared/AppGroup/"]) groups++;
                else plugins++;

                if (map[p].length) return true;   // 同一路径只取第一条

                const char *ci = getIdentifier ? getIdentifier(object) : NULL;
                if (ci && ci[0]) {
                    NSString *ident = [NSString stringWithUTF8String:ci];
                    if (ident.length) map[p] = ident;
                }
                return true;
            });
        } @catch (NSException *exception) {
            // 某个 class 查询被拒不影响其它 class
            if (self.verboseLogging) {
                NSLog(@"[wql] container class %llu: %@",
                      (unsigned long long)cls, exception.reason);
            }
        }
        freeQuery(query);
    }

    NSUInteger total = apps + groups + plugins;
    if (total == 0) {
        if (summary) *summary = @"枚举为空（全部 class 无结果）";
        return nil;
    }

    // 只返回本应用 / 本组容器时不可用：真机上的 App 容器远不止 3 个
    if (apps < 3 && groups < 3) {
        if (summary) {
            *summary = [NSString stringWithFormat:
                        @"只返回本应用容器（app %lu / group %lu / plugin %lu），不可用",
                        (unsigned long)apps, (unsigned long)groups, (unsigned long)plugins];
        }
        return nil;
    }

    if (summary) {
        *summary = [NSString stringWithFormat:@"%lu app / %lu group / %lu plugin",
                    (unsigned long)apps, (unsigned long)groups, (unsigned long)plugins];
    }
    return map;
}

/// 已知 group id → 容器路径。iOS 27 上 Telegram 的 group metadata 读不到，
/// CSStore 字符串池里也没有可解析的 bid→path，只能直接问 containermanagerd。
- (NSDictionary<NSString *, NSString *> *)containerPathsForGroupIdentifiers:
    (NSArray<NSString *> *)identifiers {
    if (!identifiers.count) return @{};

    static void *lib;
    static wql_cq_create_fn create;
    static wql_cq_iterate_fn iterate;
    static wql_cq_free_fn freeQuery;
    static wql_co_path_fn getPath;
    static wql_co_id_fn getIdentifier;
    static wql_cq_set_ids_fn setGroupIDs;
    static wql_cq_set_ids_fn setIDs;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
        lib = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!lib) return;
        create = (wql_cq_create_fn)dlsym(lib, "container_query_create");
        iterate = (wql_cq_iterate_fn)dlsym(lib, "container_query_iterate_results_sync");
        freeQuery = (wql_cq_free_fn)dlsym(lib, "container_query_free");
        getPath = (wql_co_path_fn)dlsym(lib, "container_object_get_path");
        getIdentifier = (wql_co_id_fn)dlsym(lib, "container_object_get_identifier");
        if (!getIdentifier) {
            getIdentifier = (wql_co_id_fn)dlsym(lib, "container_result_get_identifier");
        }
        setGroupIDs = (wql_cq_set_ids_fn)dlsym(lib, "container_query_set_group_identifiers");
        setIDs = (wql_cq_set_ids_fn)dlsym(lib, "container_query_set_identifiers");
    });

    if (!lib || !create || !iterate || !freeQuery || !getPath) return @{};

    NSMutableArray<NSString *> *vals = [NSMutableArray array];
    for (NSString *s in identifiers) {
        if (s.length && ![vals containsObject:s]) [vals addObject:s];
    }
    if (!vals.count) return @{};

    CFArrayRef arr = (__bridge CFArrayRef)vals;
    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];

    // 先按 group identifier 查；部分版本只认 set_identifiers，再补一轮
    for (int mode = 0; mode < 2; mode++) {
        wql_cq_set_ids_fn setter = (mode == 0) ? setGroupIDs : setIDs;
        if (!setter) continue;

        void *query = create();
        if (!query) continue;

        @try {
            setter(query, arr);
            iterate(query, ^bool(void *object) {
                if (!object) return true;
                const char *cp = getPath(object);
                if (!cp || !cp[0]) return true;

                NSString *p = WQLNormalizeQueryPath([NSString stringWithUTF8String:cp]);
                if (!p.length) return true;

                const char *ci = getIdentifier ? getIdentifier(object) : NULL;
                if (ci && ci[0]) {
                    NSString *ident = [NSString stringWithUTF8String:ci];
                    if (ident.length) out[p] = ident;
                }
                return true;
            });
        } @catch (NSException *exception) {
            if (self.verboseLogging) {
                NSLog(@"[wql] identifier query mode %d: %@", mode, exception.reason);
            }
        }
        freeQuery(query);
    }

    return out;
}

@end