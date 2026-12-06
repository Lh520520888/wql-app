#import "WQLContainerQuery.h"
#import <dlfcn.h>
#import <xpc/xpc.h>

typedef void *(*wql_cq_create_fn)(void);
typedef void (*wql_cq_set_u64_fn)(void *query, uint64_t value);
typedef void (*wql_cq_set_ids_fn)(void *query, xpc_object_t identifiers);
typedef void *(*wql_cq_result_fn)(void *query);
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

/// 已知 group id → 容器路径。按 worse_query / WQAccess 的实测参数调用：
/// class=7（App Group）、set_group_identifiers 传 xpc_string、
/// part=3（Library/Caches）、flags=0x8000000000（失败换 0x0000000800000000），
/// 用 container_query_get_single_result 取结果。
/// 之前缺 class/part/flags 且传的是 CFArray，iOS 27 上查询直接返回空。
- (NSDictionary<NSString *, NSString *> *)containerPathsForGroupIdentifiers:
    (NSArray<NSString *> *)identifiers {
    if (!identifiers.count) return @{};

    static void *lib;
    static wql_cq_create_fn create;
    static wql_cq_set_u64_fn setClass;
    static wql_cq_set_ids_fn setGroups;
    static wql_cq_set_u64_fn setPart;
    static wql_cq_set_u64_fn setFlags;
    static wql_cq_result_fn single;
    static wql_cq_free_fn freeQuery;
    static wql_co_path_fn getPath;
    static dispatch_once_t once;

    dispatch_once(&once, ^{
        lib = dlopen("/usr/lib/system/libsystem_containermanager.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!lib) return;
        create = (wql_cq_create_fn)dlsym(lib, "container_query_create");
        setClass = (wql_cq_set_u64_fn)dlsym(lib, "container_query_set_class");
        setGroups = (wql_cq_set_ids_fn)dlsym(lib, "container_query_set_group_identifiers");
        setPart = (wql_cq_set_u64_fn)dlsym(lib, "container_query_operation_set_part");
        setFlags = (wql_cq_set_u64_fn)dlsym(lib, "container_query_operation_set_flags");
        single = (wql_cq_result_fn)dlsym(lib, "container_query_get_single_result");
        freeQuery = (wql_cq_free_fn)dlsym(lib, "container_query_free");
        getPath = (wql_co_path_fn)dlsym(lib, "container_object_get_path");
    });

    if (!lib || !create || !setGroups || !single || !freeQuery || !getPath) return @{};

    NSMutableDictionary<NSString *, NSString *> *out = [NSMutableDictionary dictionary];
    for (NSString *gid in identifiers) {
        if (!gid.length || out[gid]) continue;

        // 两套 flags 都试：iOS 26/27 的私有 MCM 只认其中一套
        for (int alt = 0; alt < 2 && !out[gid]; alt++) {
            void *query = create();
            if (!query) break;

            @try {
                if (setClass) setClass(query, 7);          // app group container
                xpc_object_t ident = xpc_string_create(gid.UTF8String);
                setGroups(query, ident);
                // ARC 下 xpc_release 会被当成 -release 拦截；query 释放后由系统回收
                if (setPart) setPart(query, 3);            // Library/Caches
                if (setFlags) {
                    setFlags(query, alt ? 0x0000000800000000ULL : 0x0000008000000000ULL);
                }

                void *result = single(query);
                if (result) {
                    const char *cp = getPath(result);
                    if (cp && cp[0]) {
                        NSString *p = WQLNormalizeQueryPath([NSString stringWithUTF8String:cp]);
                        if (p.length) out[gid] = p;
                    }
                }
            } @catch (NSException *exception) {
                if (self.verboseLogging) {
                    NSLog(@"[wql] group query %@ alt=%d: %@", gid, alt, exception.reason);
                }
            }
            freeQuery(query);
        }
    }

    return out;
}

@end