#import "WQLKeepAlive.h"
#import "WQLLog.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

static const void *kWQLKeepAliveQueueKey = &kWQLKeepAliveQueueKey;

@interface WQLKeepAlive () <AVAudioPlayerDelegate>
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSTimer *renewTimer;    // 10s：重激活会话、确认在播
@property (nonatomic, strong) NSTimer *watchdog;     // 3s：掉了就自愈重建
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign) BOOL interrupted;
@property (nonatomic, assign) NSUInteger recoveries;
/// 所有状态变更都在这条串行队列上做。
/// 之前 start / ensureRunning / stop 会被主线程、后台任务到期回调、音频通知
/// 三条线程同时进来，AVAudioPlayer 被替换时旧实例在音频线程回调野指针，
/// 表现为收尾后随机闪退（SIGSEGV，崩溃兜底抓不到）。串行化后只有一个入口在改状态。
@property (nonatomic, strong) dispatch_queue_t q;
- (BOOL)startOnQueue;
- (void)rearmOnQueue:(NSString *)reason;
- (BOOL)buildPlayerOnQueue;
- (void)teardownPlayerOnQueue;
- (void)watchdogTickOnQueue;
- (void)installObserversOnce;
- (NSString *)ensureSilentFile;
- (BOOL)isOnQueue;
- (void)performSync:(dispatch_block_t)block;
- (void)performAsync:(dispatch_block_t)block;
@end

@implementation WQLKeepAlive

+ (instancetype)shared {
    static WQLKeepAlive *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [WQLKeepAlive new]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _q = dispatch_queue_create("com.jqkj.app.keepalive", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_q, kWQLKeepAliveQueueKey,
                                    (void *)kWQLKeepAliveQueueKey, NULL);
    }
    return self;
}

- (BOOL)isOnQueue {
    return dispatch_get_specific(kWQLKeepAliveQueueKey) == kWQLKeepAliveQueueKey;
}

- (void)performSync:(dispatch_block_t)block {
    if (!block) return;
    if ([self isOnQueue]) block();
    else dispatch_sync(self.q, block);
}

- (void)performAsync:(dispatch_block_t)block {
    if (!block) return;
    if ([self isOnQueue]) block();
    else dispatch_async(self.q, block);
}

#pragma mark - 对外入口

- (BOOL)start {
    __block BOOL ok = NO;
    [self performSync:^{ ok = [self startOnQueue]; }];
    return ok;
}

- (void)stop {
    [self performSync:^{
        if (!self.running) return;
        [self.renewTimer invalidate];
        self.renewTimer = nil;
        [self.watchdog invalidate];
        self.watchdog = nil;
        [self teardownPlayerOnQueue];
        self.running = NO;
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:nil];
        WQLLogLine(@"后台保活已停止");
    }];
}

/// 兜底：保活应该一直在跑，任何入口都可以调这个把状态拉回来。
- (void)ensureRunning {
    [self performSync:^{
        if (!self.running) {
            [self startOnQueue];
            return;
        }
        [self rearmOnQueue:@"ensure"];
    }];
}

- (void)rearm {
    [self performAsync:^{ [self rearmOnQueue:@"timer"]; }];
}

#pragma mark - 队列内实现

- (BOOL)startOnQueue {
    if (self.running) return YES;

    [self installObserversOnce];

    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (![session setCategory:AVAudioSessionCategoryPlayback
                  withOptions:AVAudioSessionCategoryOptionMixWithOthers
                        error:&err]) {
        WQLLogLine(@"audio session category 失败: %@", err);
        return NO;
    }
    if (![session setActive:YES error:&err]) {
        WQLLogLine(@"audio session 激活失败: %@", err);
        return NO;
    }

    if (![self buildPlayerOnQueue]) return NO;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.renewTimer invalidate];
        [self.watchdog invalidate];
        __weak typeof(self) weakSelf = self;
        self.renewTimer = [NSTimer scheduledTimerWithTimeInterval:10.0
                                                          repeats:YES
                                                            block:^(NSTimer *t) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self performAsync:^{ [self rearmOnQueue:@"renew"]; }];
        }];
        self.watchdog = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                        repeats:YES
                                                          block:^(NSTimer *t) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            [self performAsync:^{ [self watchdogTickOnQueue]; }];
        }];
    });

    self.running = YES;
    WQLLogLine(@"后台保活已启动（静音音频 + 10s 重激活 + 3s 自愈）");
    return YES;
}

- (void)teardownPlayerOnQueue {
    // 先摘 delegate / stop，再释放；顺序反了会在音频线程回调里踩到已释放实例
    self.player.delegate = nil;
    [self.player stop];
    self.player = nil;
}

- (BOOL)buildPlayerOnQueue {
    NSString *silent = [self ensureSilentFile];
    if (!silent) return NO;

    [self teardownPlayerOnQueue];

    NSError *err = nil;
    AVAudioPlayer *p = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:silent]
                                                             error:&err];
    if (!p) {
        WQLLogLine(@"静音文件加载失败: %@", err);
        return NO;
    }
    p.numberOfLoops = -1;
    p.volume = 0.01;     // 文件本身是全零，音量只是为了避免被系统判成空音轨
    p.delegate = self;
    [p prepareToPlay];
    if (![p play]) {
        WQLLogLine(@"静音播放失败");
        p.delegate = nil;
        return NO;
    }
    self.player = p;
    return YES;
}

- (void)watchdogTickOnQueue {
    if (!self.running) return;
    if (self.player.isPlaying) return;

    AVAudioSession *s = [AVAudioSession sharedInstance];
    NSError *err = nil;
    [s setActive:YES error:&err];
    if (![self buildPlayerOnQueue]) {
        WQLLogLine(@"保活自愈失败（重建播放器失败：%@）", err.localizedDescription ?: @"unknown");
        return;
    }
    self.recoveries++;
    WQLLogLine(@"保活自愈 #%lu：播放器已重建", (unsigned long)self.recoveries);
}

- (void)rearmOnQueue:(NSString *)reason {
    if (!self.running) return;
    AVAudioSession *s = [AVAudioSession sharedInstance];
    [s setActive:YES error:nil];
    if (!self.player.isPlaying) {
        if (![self.player play]) [self buildPlayerOnQueue];
    }
    if (![reason isEqualToString:@"renew"] && ![reason isEqualToString:@"timer"]) {
        WQLLogLine(@"保活已恢复（%@）", reason);
    }
}

#pragma mark - AVAudioPlayerDelegate（音频线程回调，转到队列上处理）

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)p successfully:(BOOL)flag {
    [self performAsync:^{
        if (self.running && p == self.player) [self.player play];
    }];
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)p error:(NSError *)error {
    WQLLogLine(@"保活解码错误：%@，重建播放器", error.localizedDescription);
    [self performAsync:^{
        if (self.running) [self buildPlayerOnQueue];
    }];
}

#pragma mark - 系统事件

- (void)installObserversOnce {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        [nc addObserver:self selector:@selector(onInterruption:)
                   name:AVAudioSessionInterruptionNotification object:nil];
        [nc addObserver:self selector:@selector(onMediaReset:)
                   name:AVAudioSessionMediaServicesWereResetNotification object:nil];
        [nc addObserver:self selector:@selector(onRouteChange:)
                   name:AVAudioSessionRouteChangeNotification object:nil];
        [nc addObserver:self selector:@selector(onAppActive)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    });
}

- (void)onInterruption:(NSNotification *)n {
    NSNumber *type = n.userInfo[AVAudioSessionInterruptionTypeKey];
    if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) {
        [self performAsync:^{ self.interrupted = YES; }];
        WQLLogLine(@"保活：音频被打断（来电 / Siri / 其它播放器）");
        return;
    }

    NSNumber *opt = n.userInfo[AVAudioSessionInterruptionOptionKey];
    BOOL shouldResume =
        (opt.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume) != 0;
    WQLLogLine(@"保活：打断结束%@", shouldResume ? @"，立即恢复" : @"");
    [self performAsync:^{
        self.interrupted = NO;
        [self rearmOnQueue:@"interruption-ended"];
    }];
}

- (void)onMediaReset:(NSNotification *)n {
    WQLLogLine(@"保活：音频服务被系统重置，重建播放器");
    [self performAsync:^{
        [self teardownPlayerOnQueue];
        [self rearmOnQueue:@"media-reset"];
    }];
}

- (void)onRouteChange:(NSNotification *)n {
    NSNumber *reason = n.userInfo[AVAudioSessionRouteChangeReasonKey];
    if (reason.unsignedIntegerValue != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
    WQLLogLine(@"保活：输出设备被拔掉（拔耳机等），恢复会话");
    [self performAsync:^{ [self rearmOnQueue:@"route-change"]; }];
}

- (void)onAppActive {
    [self performAsync:^{
        if (!self.running) [self startOnQueue];
        else [self rearmOnQueue:@"foreground"];
    }];
}

#pragma mark - 静音 WAV

- (NSString *)ensureSilentFile {
    NSString *p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"wql_silence.wav"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;

    uint32_t chunkSize   = 36 + 16000;
    uint32_t sampleRate  = 8000;
    uint32_t byteRate    = 16000;
    uint32_t dataLen     = 16000;
    uint16_t fmtPCM      = 1;
    uint16_t channels    = 1;
    uint16_t blockAlign  = 2;
    uint16_t bits        = 16;
    uint32_t fmtLen      = 16;

    NSMutableData *d = [NSMutableData data];
    [d appendData:[@"RIFF" dataUsingEncoding:NSASCIIStringEncoding]];
    [d appendBytes:&chunkSize length:4];
    [d appendData:[@"WAVEfmt " dataUsingEncoding:NSASCIIStringEncoding]];
    [d appendBytes:&fmtLen length:4];
    [d appendBytes:&fmtPCM length:2];
    [d appendBytes:&channels length:2];
    [d appendBytes:&sampleRate length:4];
    [d appendBytes:&byteRate length:4];
    [d appendBytes:&blockAlign length:2];
    [d appendBytes:&bits length:2];
    [d appendData:[@"data" dataUsingEncoding:NSASCIIStringEncoding]];
    [d appendBytes:&dataLen length:4];
    [d appendData:[NSMutableData dataWithLength:dataLen]];

    if (![d writeToFile:p atomically:YES]) return nil;
    return p;
}

@end