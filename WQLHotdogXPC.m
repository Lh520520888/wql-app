#import "WQLHotdogXPC.h"
#import <dispatch/dispatch.h>
#import <errno.h>

#pragma mark - 协议声明

// 回包三个参数：wrapper / bookmark / error。少一个会被 daemon 回 INTERRUPTED。
@protocol WQLHDVoiceShortcuts <NSObject>
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id _Nullable wrapper, NSData *_Nullable bookmark, NSError *_Nullable error))completion;
@end

// NSXPCConnection 的初始化器在 iOS SDK 上被标 unavailable，用自声明协议绕开。
@protocol WQLHDXPCConnection <NSObject>
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
@property (readwrite, strong) NSXPCInterface *remoteObjectInterface;
- (void)setInterruptionHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(void))handler;
- (void)resume;
- (void)invalidate;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
@end

#pragma mark - 状态

static id<WQLHDVoiceShortcuts> gProxy = nil;
static id gConnection = nil;
static BOOL gConnected = NO;
static CFAbsoluteTime gLastFailure = 0;
static NSString *gLastError = nil;
static WQLHDServiceState gLastState = WQLHDServiceUnknown;

static const NSTimeInterval kWQLHDConnectRetry = 5.0;
static const NSTimeInterval kWQLHDTimeout = 3.0;

static NSCondition *wqx_gate(void)
{
    static NSCondition *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [NSCondition new]; });
    return c;
}

static void wqx_close(void)
{
    id conn = gConnection;
    gConnection = nil;
    gProxy = nil;
    gConnected = NO;
    if (conn) [(id<WQLHDXPCConnection>)conn invalidate];
}

#pragma mark - 单飞连接

static BOOL wqx_attempt(NSString **outError)
{
    Class connClass = NSClassFromString(@"NSXPCConnection");
    Class ifaceClass = NSClassFromString(@"NSXPCInterface");
    if (!connClass || !ifaceClass) {
        if (outError) *outError = @"NSXPCConnection 不可用";
        return NO;
    }

    id<WQLHDXPCConnection> conn = [(id<WQLHDXPCConnection>)[connClass alloc]
        initWithMachServiceName:@"com.apple.siri.VoiceShortcuts.xpc" options:0];
    if (!conn) {
        if (outError) *outError = @"打开 VoiceShortcuts.xpc 失败";
        return NO;
    }

    Protocol *real = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    id<NSXPCInterface> iface = [(id)ifaceClass interfaceWithProtocol:real ?: @protocol(WQLHDVoiceShortcuts)];
    if (!real) {
        // 回包第 0 参要允许 FPSandboxingURLWrapper，否则解包失败
        Class wrapper = NSClassFromString(@"FPSandboxingURLWrapper");
        SEL resolve = @selector(resolveBookmarkData:completion:);
        if (wrapper && [(NSXPCInterface *)iface respondsToSelector:@selector(classesForSelector:argumentIndex:ofReply:)]) {
            NSSet *existing = [(NSXPCInterface *)iface classesForSelector:resolve argumentIndex:0 ofReply:YES];
            NSMutableSet *allow = existing ? [existing mutableCopy] : [NSMutableSet set];
            [allow addObject:wrapper];
            [(NSXPCInterface *)iface setClasses:allow forSelector:resolve argumentIndex:0 ofReply:YES];
        }
    }

    conn.remoteObjectInterface = (NSXPCInterface *)iface;

    [conn setInterruptionHandler:^{
        gConnected = NO;
        gProxy = nil;
        gLastState = WQLHDServiceNotRunning;
    }];
    [conn setInvalidationHandler:^{
        gConnected = NO;
        gProxy = nil;
        gConnection = nil;
    }];
    [conn resume];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    __block NSError *xerr = nil;

    id<WQLHDVoiceShortcuts> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        if (!xerr) xerr = error;
        dispatch_semaphore_signal(sem);
    }];

    // 探针用自己 tmp 的书签（保留 extension 记录；17.3.1 上不带会被拒）
    NSString *tmp = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSURL *tu = [NSURL fileURLWithPath:tmp];
    NSData *selfBM = [tu bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:NULL];

    @try {
        [proxy resolveBookmarkData:selfBM ?: [NSData data]
                        completion:^(id wrapper, NSData *bookmark, NSError *error) {
            replied = YES;
            if (error && !xerr) xerr = error;
            dispatch_semaphore_signal(sem);
        }];
    } @catch (NSException *ex) {
        if (outError) *outError = [NSString stringWithFormat:@"resolveBookmarkData 抛异常：%@", ex.reason ?: ex.name];
        [(id<WQLHDXPCConnection>)conn invalidate];
        return NO;
    }

    BOOL timedOut = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kWQLHDTimeout * NSEC_PER_SEC))) != 0;
    if (timedOut || !replied || xerr) {
        if (outError) {
            *outError = timedOut ? @"VoiceShortcuts XPC 超时(3s)"
                     : xerr ? [NSString stringWithFormat:@"%@ (%ld)", xerr.domain, (long)xerr.code]
                            : @"VoiceShortcuts XPC 无回包";
        }
        if (timedOut) gLastState = WQLHDServiceNotAnswering;
        else if (xerr && [xerr.domain isEqualToString:NSCocoaErrorDomain] &&
                 (xerr.code == 4097 || xerr.code == 4099)) gLastState = WQLHDServiceNotRunning;
        else if (xerr && [xerr.domain isEqualToString:NSPOSIXErrorDomain] && xerr.code == EPERM)
            gLastState = WQLHDServiceRefusing;
        else gLastState = WQLHDServiceUnknown;
        [(id<WQLHDXPCConnection>)conn invalidate];
        return NO;
    }

    gConnection = conn;
    gProxy = proxy;
    gConnected = YES;
    gLastState = WQLHDServiceAnswering;
    return YES;
}

@implementation WQLHotdogXPC

+ (BOOL)connectWithError:(NSString **)error
{
    if (gConnected && gConnection && gProxy) return YES;

    NSCondition *gate = wqx_gate();
    [gate lock];
    if (gConnected && gConnection && gProxy) { [gate unlock]; return YES; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gLastFailure > 0 && now - gLastFailure < kWQLHDConnectRetry) {
        if (error) *error = gLastError ?: @"上次连接失败（5 秒内不重试）";
        [gate unlock];
        return NO;
    }
    [gate unlock];

    [gate lock];                       // 单飞：同一时刻只一个尝试
    NSString *err = nil;
    BOOL ok = wqx_attempt(&err);
    if (!ok) {
        gLastFailure = CFAbsoluteTimeGetCurrent();
        gLastError = err;
    } else {
        gLastFailure = 0;
        gLastError = nil;
    }
    [gate unlock];

    if (!ok && error) *error = err ?: @"连接失败";
    return ok;
}

+ (BOOL)resolveBookmark:(NSData *)bm
                   path:(NSString **)outPath
                  scope:(NSData **)outScope
                timeout:(NSTimeInterval)timeout
                  error:(NSString **)error
{
    if (!bm.length) {
        if (error) *error = @"空书签";
        return NO;
    }
    NSString *cerr = nil;
    if (![self connectWithError:&cerr]) {
        if (error) *error = cerr;
        return NO;
    }

    id<WQLHDVoiceShortcuts> proxy = gProxy;
    if (!proxy) {
        if (error) *error = @"没有可用的 XPC 代理";
        return NO;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *path = nil;
    __block NSData *scope = nil;
    __block NSError *xerr = nil;
    __block BOOL replied = NO;

    @try {
        [proxy resolveBookmarkData:bm completion:^(id wrapper, NSData *bookmark, NSError *e) {
            replied = YES;
            if (e) xerr = e;
            if (wrapper) {
                id u = nil;
                @try { u = [wrapper valueForKey:@"URL"]; } @catch (__unused NSException *ex) {}
                if ([u isKindOfClass:NSURL.class]) path = [(NSURL *)u path];
            }
            if ([bookmark isKindOfClass:NSData.class]) scope = bookmark;
            dispatch_semaphore_signal(sem);
        }];
    } @catch (NSException *ex) {
        if (error) *error = [NSString stringWithFormat:@"resolve 抛异常：%@", ex.reason ?: ex.name];
        return NO;
    }

    NSTimeInterval t = timeout > 0 ? timeout : kWQLHDTimeout;
    BOOL timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC))) != 0;
    if (timedOut) {
        if (error) *error = @"解析书签超时";
        return NO;
    }
    if (xerr) {
        if (error) *error = [NSString stringWithFormat:@"%@ (%ld)", xerr.domain, (long)xerr.code];
        return NO;
    }
    if (!replied) {
        if (error) *error = @"解析书签无回包";
        return NO;
    }
    if (!scope.length) {
        if (error) *error = @"daemon 没给 scope";
        return NO;
    }
    if (outPath) *outPath = path;
    if (outScope) *outScope = scope;
    return YES;
}

+ (WQLHDServiceState)probeServiceWithSeconds:(NSTimeInterval *)seconds detail:(NSString **)detail
{
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    NSString *err = nil;
    BOOL ok = [self connectWithError:&err];
    if (seconds) *seconds = CFAbsoluteTimeGetCurrent() - start;
    if (detail) *detail = ok ? @"可达" : (err ?: @"不可达");
    if (ok) return WQLHDServiceAnswering;
    return gLastState != WQLHDServiceUnknown ? gLastState : WQLHDServiceUnknown;
}

+ (WQLHDServiceState)lastState { return gLastState; }

+ (NSString *)stateName
{
    switch (gLastState) {
        case WQLHDServiceAnswering:  return @"可达";
        case WQLHDServiceNotRunning: return @"未运行(4097)";
        case WQLHDServiceNotAnswering: return @"超时";
        case WQLHDServiceRefusing:   return @"卡死(EPERM，需重启)";
        default:                     return @"未知";
    }
}

+ (void)reset
{
    NSCondition *gate = wqx_gate();
    [gate lock];
    wqx_close();
    gLastFailure = 0;
    gLastError = nil;
    gLastState = WQLHDServiceUnknown;
    [gate unlock];
}

@end