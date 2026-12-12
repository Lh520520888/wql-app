#import "WQLAppDelegate.h"
#import "WQLViewController.h"
#import "WQLKeepAlive.h"
#import "WQLLog.h"

@interface WQLAppDelegate ()
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTask;
@end

@implementation WQLAppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    WQLLogInstallCrashHandler();
    _bgTask = UIBackgroundTaskInvalid;

    UIDevice *dev = [UIDevice currentDevice];
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *idfv = dev.identifierForVendor.UUIDString ?: @"-";
    WQLLogLine(@"===== 启动 v%@ | %@ | %@ %@ | idfv=%@ =====",
               ver ?: @"?",
               dev.model,
               dev.systemName, dev.systemVersion,
               idfv);

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    // 与登录页同色：避免从启动屏切到第一帧时闪一下别的底色
    self.window.backgroundColor = [UIColor colorWithRed:7.0 / 255.0
                                                  green:11.0 / 255.0
                                                   blue:20.0 / 255.0
                                                  alpha:1.0];
    self.window.rootViewController = [WQLViewController new];
    [self.window makeKeyAndVisible];

    // 启动即拉起保活：这样即使还没开始扫描，切后台/锁屏也不会被挂起
    [[WQLKeepAlive shared] start];
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    WQLLogLine(@"进入后台：保活接管");
    [[WQLKeepAlive shared] ensureRunning];

    if (self.bgTask != UIBackgroundTaskInvalid) return;
    __weak typeof(self) weakSelf = self;
    self.bgTask = [application beginBackgroundTaskWithName:@"wql.keepalive"
                                         expirationHandler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        WQLLogLine(@"后台任务到期，再拉一次保活");
        [self endBgTask];
        [[WQLKeepAlive shared] ensureRunning];
    }];
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    WQLLogLine(@"回到前台");
    [self endBgTask];
    [[WQLKeepAlive shared] ensureRunning];
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [[WQLKeepAlive shared] ensureRunning];
}

- (void)applicationWillTerminate:(UIApplication *)application {
    WQLLogLine(@"进程即将结束（系统主动杀）");
    [self endBgTask];
}

- (void)endBgTask {
    // 到期回调在后台线程、前台切换在主线程，两边都会走这里；
    // 不加锁会同时对同一个 id 调 endBackgroundTask，系统直接抛异常把进程带走。
    @synchronized (self) {
        if (self.bgTask == UIBackgroundTaskInvalid) return;
        [[UIApplication sharedApplication] endBackgroundTask:self.bgTask];
        self.bgTask = UIBackgroundTaskInvalid;
    }
}

@end
