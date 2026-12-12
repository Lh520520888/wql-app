#import "WQLLog.h"
#import <dispatch/dispatch.h>
#import <stdarg.h>
#import <stdio.h>
#import <time.h>
#import <string.h>
#import <unistd.h>
#import <fcntl.h>
#import <signal.h>
#import <execinfo.h>

static NSString *gLogPath = nil;
static NSLock *gLogLock = nil;
static char gLogPathC[1024] = {0};
static char gCrashFlagC[1024] = {0};
static volatile sig_atomic_t gInSignalHandler = 0;

static void WQLLogSetup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES).firstObject;
        if (!docs.length) docs = NSTemporaryDirectory();
        gLogPath = [docs stringByAppendingPathComponent:@"wql.log"];
        gLogLock = [NSLock new];

        // 信号处理里只能碰 C 字符串 / 裸 fd，路径在启动时先转好
        strncpy(gLogPathC, gLogPath.fileSystemRepresentation, sizeof(gLogPathC) - 1);
        NSString *flag = [docs stringByAppendingPathComponent:@"wql_crash.flag"];
        strncpy(gCrashFlagC, flag.fileSystemRepresentation, sizeof(gCrashFlagC) - 1);
    });
}

NSString *WQLLogFilePath(void) {
    WQLLogSetup();
    return gLogPath;
}

void WQLLogReset(void) {
    WQLLogSetup();
    [gLogLock lock];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:gLogPath error:nil];
    [fm removeItemAtPath:[gLogPath stringByAppendingString:@".1"] error:nil];
    [gLogLock unlock];
}

void WQLLogLine(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    NSLog(@"[WQL] %@", msg);

    WQLLogSetup();

    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    char ts[32];
    strftime(ts, sizeof(ts), "%m-%d %H:%M:%S", &tmv);

    // 同步写 + fflush：进程被系统杀掉或崩溃时，已打印的行不会丢
    [gLogLock lock];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attr = [fm attributesOfItemAtPath:gLogPath error:nil];
    if ([attr[NSFileSize] unsignedLongLongValue] > 2ULL * 1024 * 1024) {
        NSString *old = [gLogPath stringByAppendingString:@".1"];
        [fm removeItemAtPath:old error:nil];
        [fm moveItemAtPath:gLogPath toPath:old error:nil];
    }

    FILE *fp = fopen(gLogPath.fileSystemRepresentation, "a");
    if (fp) {
        fprintf(fp, "[%s] %s\n", ts, msg.UTF8String);
        fflush(fp);
        fclose(fp);
    }

    [gLogLock unlock];
}

#pragma mark - 崩溃兜底

static void WQLLogHandleException(NSException *e) {
    WQLLogLine(@"!!! 未捕获异常 name=%@ reason=%@", e.name, e.reason);
    for (NSString *line in e.callStackSymbols) {
        WQLLogLine(@"    %@", line);
    }
}

/// 信号处理体：只做 async-signal-safe 的事（open/write/close/backtrace_symbols_fd）。
/// 之前只兜 ObjC 异常，SIGSEGV / SIGBUS 这类内存访问崩溃直接静默消失，
/// 日志尾部干净得像正常退出，所以一直看不出闪退原因。
static void WQLSignalHandler(int sig, siginfo_t *info, void *ctx) {
    if (gInSignalHandler) _exit(1);
    gInSignalHandler = 1;

    char head[256];
    int n = snprintf(head, sizeof(head),
                     "\n[CRASH] signal=%d(%s) addr=%p  —— 进程崩溃，栈如下 ——\n",
                     sig, strsignal(sig), (void *)(info ? info->si_addr : NULL));
    int fd = open(gLogPathC, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd >= 0) {
        if (n > 0) write(fd, head, (size_t)n);
        void *frames[64];
        int cnt = backtrace(frames, 64);
        if (cnt > 0) backtrace_symbols_fd(frames, cnt, fd);
        close(fd);
    }

    int ff = open(gCrashFlagC, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (ff >= 0) {
        char b[64];
        int m = snprintf(b, sizeof(b), "signal=%d", sig);
        if (m > 0) write(ff, b, (size_t)m);
        close(ff);
    }

    // 复位后重新抛给系统，设备上仍会生成标准的 .ips 崩溃报告
    signal(sig, SIG_DFL);
    raise(sig);
}

static void WQLInstallSignalHandlers(void) {
    int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP };
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = WQLSignalHandler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}

void WQLLogInstallCrashHandler(void) {
    WQLLogSetup();

    NSSetUncaughtExceptionHandler(&WQLLogHandleException);
    WQLInstallSignalHandlers();

    // 上次进程如果崩过，标记文件还在：把信号号写进本次日志的开头，
    // 这样服务器上收到的日志第一行就能看到「上一轮是怎么没的」。
    char buf[128] = {0};
    int fd = open(gCrashFlagC, O_RDONLY);
    if (fd >= 0) {
        ssize_t r = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        unlink(gCrashFlagC);
        if (r > 0) {
            buf[r] = 0;
            WQLLogLine(@"!!! 上次运行发生过崩溃（%s），完整栈在日志尾部 [CRASH] 段",
                       buf);
        } else {
            WQLLogLine(@"!!! 上次运行发生过崩溃（信号未知），完整栈在日志尾部 [CRASH] 段");
        }
    }

    WQLLogLine(@"崩溃兜底已安装（ObjC 异常 + SIGSEGV/SIGBUS/SIGABRT/SIGILL/SIGFPE/SIGTRAP）");
}