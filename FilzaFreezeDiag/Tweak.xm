/*
 * FilzaFreezeDiag 0.1.2 — 只注入 Filza (com.tigisoftware.Filza) 的只读诊断插件
 *
 * 目的：抓 Filza 从 Minis Pro 切回后“灰屏卡死”时主线程停在哪里。
 * 只读：只写自己的日志（默认 /var/mobile/Library/Caches/filzafreeze.log），
 *       不改任何界面 / 动画 / 窗口状态。
 *
 * 日志标记：
 *   [BOOT]      启动信息（pid/uid/路径/已加载的注入插件）
 *   [NOTIFY]    App 前后台、窗口可见性、Scene 生命周期的通知
 *   [UI]        present / dismiss 的视图控制器类名（用于识别分享面板）
 *   [WATCHDOG]  主线程心跳超过 1.5s 未响应 → 抓主线程调用栈
 *   [#nn ...]   主线程 backtrace 帧（module + symbol + offset）
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdio.h>
#import <stdarg.h>
#import <string.h>
#import <signal.h>
#import <pthread.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <time.h>
#import <errno.h>

/* iOS SDK 有时不声明这两个 dyld 查询函数，这里自行声明 */
extern uint32_t _dyld_image_count(void);
extern const char *_dyld_get_image_name(uint32_t index);

#define FFDIAG_VERSION "0.1.2"
#define FFDIAG_MAX_LOG_BYTES (512 * 1024)

static int gFd = -1;
static char gLogPath[512] = "";
static volatile sig_atomic_t gDumping = 0;
static pthread_t gMainPthread = NULL;
static volatile uint64_t gLastBeatMs = 0;
static volatile int gWatchdogStarted = 0;

static uint64_t ffNowMs(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void ffRawWrite(const char *s, size_t n) {
    if (gFd < 0 || !s || n == 0) return;
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(gFd, s + off, n - off);
        if (w <= 0) break;
        off += (size_t)w;
    }
}

static void ffLog(const char *fmt, ...) {
    if (gFd < 0) return;
    char buf[2048];
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv;
    localtime_r(&ts.tv_sec, &tmv);
    int n = snprintf(buf, sizeof(buf), "[%02d:%02d:%02d.%03ld][%d] ",
                     tmv.tm_hour, tmv.tm_min, tmv.tm_sec,
                     (long)(ts.tv_nsec / 1000000L), (int)getpid());
    if (n < 0) return;
    if ((size_t)n >= sizeof(buf)) n = (int)sizeof(buf) - 1;
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(buf + n, sizeof(buf) - (size_t)n - 1, fmt, ap);
    va_end(ap);
    if (m < 0) return;
    size_t len = (size_t)n + (size_t)m;
    if (len > sizeof(buf) - 2) len = sizeof(buf) - 2;
    buf[len++] = '\n';
    ffRawWrite(buf, len);
}

/* ---------- 主线程卡死信号处理：在卡住的主线程上跑 backtrace ---------- */

static void ffHangSignalHandler(int sig, siginfo_t *info, void *uctx) {
    (void)sig; (void)info; (void)uctx;
    if (gDumping) return;
    gDumping = 1;
    const char *hdr = "===== MAIN THREAD BACKTRACE BEGIN =====\n";
    ffRawWrite(hdr, strlen(hdr));
    void *frames[96];
    int n = backtrace(frames, 96);
    char line[768];
    for (int i = 0; i < n; i++) {
        Dl_info di;
        memset(&di, 0, sizeof(di));
        if (dladdr(frames[i], &di) && di.dli_fname) {
            const char *sym = di.dli_sname ? di.dli_sname : "?";
            long off = di.dli_saddr ? (long)((char *)frames[i] - (char *)di.dli_saddr) : 0;
            int k = snprintf(line, sizeof(line), "  #%02d %p %s + %ld  <%s>\n",
                             i, frames[i], sym, off, di.dli_fname);
            if (k > 0) ffRawWrite(line, (size_t)(k < (int)sizeof(line) ? k : (int)sizeof(line) - 1));
        } else {
            int k = snprintf(line, sizeof(line), "  #%02d %p <unknown>\n", i, frames[i]);
            if (k > 0) ffRawWrite(line, (size_t)(k < (int)sizeof(line) ? k : (int)sizeof(line) - 1));
        }
    }
    const char *ftr = "===== MAIN THREAD BACKTRACE END =====\n";
    ffRawWrite(ftr, strlen(ftr));
    gDumping = 0;
}

/* ---------- 看门狗线程 ---------- */

static void *ffWatchdogMain(void *arg) {
    (void)arg;
    uint64_t hangStart = 0;
    int dumpsThisHang = 0;
    while (1) {
        /* 往主队列丢一个心跳块：主线程没卡住就会立刻执行 */
        dispatch_async(dispatch_get_main_queue(), ^{
            gLastBeatMs = ffNowMs();
        });
        usleep(250 * 1000);

        uint64_t now = ffNowMs();
        uint64_t beat = gLastBeatMs;
        uint64_t lag = now > beat ? now - beat : 0;

        if (lag > 1500) {
            if (hangStart == 0) {
                hangStart = now;
                dumpsThisHang = 0;
                ffLog("[WATCHDOG] MAIN HANG detected lag=%llums",
                      (unsigned long long)lag);
            }
            if (dumpsThisHang < 3) {
                dumpsThisHang++;
                ffLog("[WATCHDOG] dump #%d lag=%llums main_pthread=%p",
                      dumpsThisHang, (unsigned long long)lag, (void *)gMainPthread);
                if (gMainPthread != NULL) {
                    pthread_kill(gMainPthread, SIGUSR1);
                }
                usleep(800 * 1000);
            }
        } else if (hangStart != 0) {
            ffLog("[WATCHDOG] MAIN RECOVERED after %llums",
                  (unsigned long long)(now - hangStart));
            hangStart = 0;
            dumpsThisHang = 0;
        }
    }
    return NULL;
}

static void ffStartWatchdog(void) {
    if (gWatchdogStarted) return;
    gWatchdogStarted = 1;

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = ffHangSignalHandler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR1, &sa, NULL);

    if (pthread_main_np()) {
        gMainPthread = pthread_self();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            gMainPthread = pthread_self();
        });
    }
    gLastBeatMs = ffNowMs();

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_create(&th, &attr, ffWatchdogMain, NULL);
    pthread_attr_destroy(&attr);
}

/* ---------- 启动时记录已加载的注入插件 / 环境 ---------- */

static void ffLogBootInfo(void) {
    ffLog("[BOOT] FilzaFreezeDiag %s loaded", FFDIAG_VERSION);
    ffLog("[BOOT] pid=%d uid=%d euid=%d", (int)getpid(), (int)getuid(), (int)geteuid());
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    NSString *bpath = [[NSBundle mainBundle] bundlePath];
    NSString *exe = [[NSBundle mainBundle] executablePath];
    ffLog("[BOOT] bundle=%s path=%s", bid ? [bid UTF8String] : "?",
          bpath ? [bpath UTF8String] : "?");
    ffLog("[BOOT] exe=%s", exe ? [exe UTF8String] : "?");

    const char *yl = getenv("DYLD_INSERT_LIBRARIES");
    ffLog("[BOOT] DYLD_INSERT_LIBRARIES=%s", yl ? yl : "(null)");
    const char *dyl = getenv("DYLD_LIBRARY_PATH");
    ffLog("[BOOT] DYLD_LIBRARY_PATH=%s", dyl ? dyl : "(null)");

    uint32_t count = _dyld_image_count();
    int logged = 0;
    for (uint32_t i = 0; i < count && logged < 80; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, "DynamicLibraries") || strstr(name, "TweakInject") ||
            strstr(name, "Substrate") || strstr(name, "Zetsu") || strstr(name, "FilzaPlus") ||
            strstr(name, "ElleKit") || strstr(name, "TweakLoader") || strstr(name, "libhooker") ||
            strstr(name, "Tweak")) {
            ffLog("[IMG] %s", name);
            logged++;
        }
    }
    ffLog("[BOOT] dyld images total=%u tweaklike=%d", count, logged);
}

/* ---------- 打开日志文件 ---------- */

static void ffOpenLog(void) {
    char sandboxPath[1024];
    NSString *home = NSHomeDirectory();
    NSString *cacheDir = [home stringByAppendingPathComponent:@"Library/Caches"];
    [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    snprintf(sandboxPath, sizeof(sandboxPath), "%s/filzafreeze.log", [cacheDir fileSystemRepresentation]);
    const char *cands[] = {
        sandboxPath,
        "/var/mobile/Library/Caches/filzafreeze.log",
        "/var/tmp/filzafreeze.log",
        "/tmp/filzafreeze.log",
        NULL
    };
    int lastErr = 0;
    for (int i = 0; cands[i]; i++) {
        int fd = open(cands[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) {
            gFd = fd;
            snprintf(gLogPath, sizeof(gLogPath), "%s", cands[i]);
            NSLog(@"[FilzaFreezeDiag] log opened: %s", gLogPath);
            break;
        }
        lastErr = errno;
        NSLog(@"[FilzaFreezeDiag] log open failed path=%s errno=%d (%s)", cands[i], lastErr, strerror(lastErr));
    }
    if (gFd < 0) {
        NSLog(@"[FilzaFreezeDiag] FATAL: all log paths failed, last errno=%d (%s)", lastErr, strerror(lastErr));
        return;
    }

    /* 简单轮转：过大时改名，开始新文件 */
    struct stat st;
    if (stat(gLogPath, &st) == 0 && st.st_size > FFDIAG_MAX_LOG_BYTES) {
        close(gFd);
        gFd = -1;
        char oldp[540];
        snprintf(oldp, sizeof(oldp), "%s.old", gLogPath);
        unlink(oldp);
        rename(gLogPath, oldp);
        gFd = open(gLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    }
    if (gFd >= 0) {
        ffLog("[BOOT] ---- new session log=%s size=%lld ----", gLogPath,
              (long long)st.st_size);
    }
}

/* ---------- 通知观察 ---------- */

static void ffObserveName(NSString *name) {
    if (!name) return;
    NSString *copy = [name copy];
    [[NSNotificationCenter defaultCenter] addObserverForName:name
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        id obj = note.object;
        const char *cls = obj ? class_getName([obj class]) : "-";
        ffLog("[NOTIFY] %s obj=%s", [copy UTF8String], cls);
    }];
}

static void ffRegisterNotifications(void) {
    NSArray<NSString *> *names = @[
        UIApplicationWillResignActiveNotification,
        UIApplicationDidBecomeActiveNotification,
        UIApplicationDidEnterBackgroundNotification,
        UIApplicationWillEnterForegroundNotification,
        UIApplicationWillTerminateNotification,
        UIApplicationDidReceiveMemoryWarningNotification,
        UIWindowDidBecomeVisibleNotification,
        UIWindowDidBecomeHiddenNotification,
        UIWindowDidBecomeKeyNotification,
        UIWindowDidResignKeyNotification,
        UISceneWillDeactivateNotification,
        UISceneDidActivateNotification,
        UISceneDidEnterBackgroundNotification,
        UISceneWillEnterForegroundNotification,
    ];
    for (NSString *n in names) ffObserveName(n);
}

%hook UIViewController
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    ffLog("[UI] present <%s> animated=%d", vc ? class_getName([vc class]) : "nil", animated);
    %orig;
}
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))completion {
    ffLog("[UI] dismiss <%s> animated=%d", class_getName([self class]), animated);
    %orig;
}
%end

%ctor {
    ffOpenLog();
    ffLogBootInfo();
    ffRegisterNotifications();
    ffStartWatchdog();
    ffLog("[BOOT] watchdog + notifications ready");
}
