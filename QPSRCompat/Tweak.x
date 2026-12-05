// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（方案 A / 双进程）
//
// 背景与分析（基于对 QuickPrefs / SettingsRevamp 二进制的实际反汇编）：
//   QuickPrefs 注入 SpringBoard + Preferences：
//     * SpringBoard：hook _openURL: + 3D Touch activateShortcut... 发 prefs: URL
//     * Preferences：hook sendAction:to:from:forEvent: / cellForRowAtIndexPath: 注入快捷项，
//       点击后走系统 PSURLManager 的 processURL:animated:fromSearch:withCompletion: 打开
//       `prefs:root=%@&path=%@`（它自己也会 hook _openURL: 并保存原始 IMP 直接调用，
//       导致单纯 hook _openURL: 会被它绕过 —— 这是之前不弹窗的真正原因）。
//   SettingsRevamp 只注入 Preferences，hook PSURLManager 的同名 processURL:... 方法与
//   PSListController，对 specifiers 重新收纳分组。设置 App 后台驻留时导航栈被重组，
//   QuickPrefs 的 path 定位失效 → 卡在设置一级页。
//
// 方案 A（本实现）：
//   不修改任何设置内部导航控制器 / push 逻辑。
//     * Preferences 进程：hook PSURLManager -processURL:animated:fromSearch:withCompletion:
//       （QuickPrefs 与 Revamp 都依赖的必经路由点，绕不过），拦到 prefs: URL 后写 pending +
//       发 Darwin 通知转交 SpringBoard；自身不杀进程、不改导航，拦截本次等待用户确认。
//       2.5 秒未处理则超时兜底直接放行，绝不让跳转丢失。
//     * SpringBoard 进程：hook _openURL: 捕获 3D Touch 跳转，并接收 Preferences 的转发通知，
//       统一弹确认框；点「注销并跳转」才关闭 Preferences、短暂延时，用原始 _openURL: IMP
//       重新打开目标 URL，让设置冷启动、导航栈重建；点「取消」直接放行。
//
// 关键取舍：Preferences 侧不再 hook UIApplication _openURL: —— 那会误拦打开偏好面板自身的
// prefs: URL，导致「删后台后进不去插件设置页」。只 hook PSURLManager 的 processURL:，
// 精准命中 QuickPrefs 跳转，不影响 PreferenceLoader 面板。
//
// 适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide(隐根) / ElleKit / arm64e / rootless

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <signal.h>
#include <string.h>
#include <errno.h>
#include <stdlib.h>
#include <spawn.h>

extern char **environ; // posix_spawn 需要

#define QP_PREFS_BUNDLE  @"com.apple.Preferences"
#define QP_SB_BUNDLE     @"com.apple.springboard"
#define QP_DEFAULTS      @"com.netskao.qpsrcompat"
#define QP_KEY_ENABLED   @"Enabled"
#define QP_REOPEN_DELAY  0.45
#define QP_FORWARD_TIMEOUT 2.5
#define QP_JUMP_NOTIFY   "com.netskao.qpsrcompat.jump"
// reopen 后 Preferences 冷启动会重新发 prefs: URL（裸 prefs: / 大写 Prefs:root=），
// 若再被本补丁拦截就会「弹窗→kill→reopen→再拦截」死循环，最终反复 SIGKILL 崩溃。
// 确认 reopen 前写一个带时间戳的 skip 标记，Preferences 在该窗口内直接放行。
#define QP_SKIP_WINDOW  6.0

static BOOL QPIsPrefs = NO;
static BOOL QPIsSpringBoard = NO;

@interface UIApplication (QPSRPrivate)
- (BOOL)_openURL:(NSURL *)url;
@end

// PSURLManager 设置内路由核心（私有类），QuickPrefs 与 Revamp 都依赖它
@interface PSURLManager : NSObject
+ (instancetype)sharedManager;
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion;
@end

// ---------------- 日志 ----------------
static NSArray *QPLogPaths(void) {
    return @[@"/var/mobile/Library/Caches/QPSRCompat.log",
             @"/var/mobile/Media/QPSRCompat.log",
             @"/tmp/QPSRCompat.log",
             @"/var/jb/var/mobile/Library/Caches/QPSRCompat.log"];
}

static void QPLog(NSString *text) {
    @autoreleasepool {
        NSString *line = [text stringByAppendingString:@"\n"];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in QPLogPaths()) {
            @try {
                NSFileManager *fm = [NSFileManager defaultManager];
                if (![fm fileExistsAtPath:path]) {
                    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                  withIntermediateDirectories:YES attributes:nil error:NULL];
                    [fm createFileAtPath:path contents:nil attributes:nil];
                }
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (fh) {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                    [fh closeFile];
                }
            } @catch (NSException *e) { }
        }
    }
}

// ---------------- 开关 ----------------
static BOOL QPEnabled(void) {
    @try {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue(
            (__bridge CFStringRef)QP_KEY_ENABLED,
            (__bridge CFStringRef)QP_DEFAULTS));
        if (v) {
            if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
            return YES;
        }
    } @catch (NSException *e) { }

    NSArray *paths = @[
        @"/var/jb/var/mobile/Library/Preferences/com.netskao.qpsrcompat.plist",
        @"/var/mobile/Library/Preferences/com.netskao.qpsrcompat.plist"
    ];
    for (NSString *p in paths) {
        @try {
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
            if (d && [d objectForKey:QP_KEY_ENABLED]) {
                return [[d objectForKey:QP_KEY_ENABLED] boolValue];
            }
        } @catch (NSException *e) { }
    }
    return YES;
}

// 判断是否是 QuickPrefs 的 prefs: 私有跳转 URL
static BOOL QPIsPrefsURL(NSURL *url) {
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    // 裸 prefs: / 只有 scheme 没有 root/path 的，是系统自身跳转或设置冷启动噪音，不拦。
    NSString *abs = [url absoluteString];
    NSString *body = abs.length > ([scheme length] + 1) ? [abs substringFromIndex:([scheme length] + 1)] : @"";
    if (![body length]) return NO;
    return YES;
}

// ---------------- 跨进程 reopen 放行标记 ----------------
// SpringBoard 确认 reopen 前写当前时间；Preferences 的 processURL hook 若在窗口内
// 命中标记则直接放行（这是补丁自己 reopen 触发的冷启动 URL，不是用户新跳转）。
static NSArray *QPSkipPaths(void) {
    return @[@"/var/mobile/Library/Caches/QPSRCompat.skip",
             @"/tmp/QPSRCompat.skip",
             @"/var/jb/var/mobile/Library/Caches/QPSRCompat.skip"];
}

static void QPMarkSkip(void) {
    NSString *ts = [NSString stringWithFormat:@"%.3f", [[NSDate date] timeIntervalSince1970]];
    NSData *data = [ts dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *p in QPSkipPaths()) {
        @try { [data writeToFile:p atomically:YES]; } @catch (NSException *e) { }
    }
}

static BOOL QPSkipActive(void) {
    BOOL active = NO;
    for (NSString *p in QPSkipPaths()) {
        @try {
            NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
            double ts = [s doubleValue];
            // 不在此删除：冷启动可能连发多个 URL，窗口内全部放行；过期自然失效。
            if (ts > 0 && ([[NSDate date] timeIntervalSince1970] - ts) < QP_SKIP_WINDOW) {
                active = YES;
            }
        } @catch (NSException *e) { }
    }
    return active;
}

// ---------------- 跨进程 pending ----------------
static NSArray *QPPendingPaths(void) {
    return @[@"/var/mobile/Library/Caches/QPSRCompat.pending",
             @"/tmp/QPSRCompat.pending",
             @"/var/jb/var/mobile/Library/Caches/QPSRCompat.pending"];
}

static void QPWritePending(NSString *abs) {
    for (NSString *p in QPPendingPaths()) {
        @try {
            [[abs dataUsingEncoding:NSUTF8StringEncoding] writeToFile:p atomically:YES];
        } @catch (NSException *e) { }
    }
}

static NSString *QPReadPendingAndClear(void) {
    NSString *found = nil;
    for (NSString *p in QPPendingPaths()) {
        @try {
            NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
            if (s.length && !found) found = s;
            if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
                [[NSFileManager defaultManager] removeItemAtPath:p error:NULL];
            }
        } @catch (NSException *e) { }
    }
    return found;
}

static void QPNotifyJump(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR(QP_JUMP_NOTIFY), NULL, NULL, true);
}

// ---------------- 查找 / 关闭 Preferences ----------------
static int QPFindPID(const char *name) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0) return -1;
    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return -1;
    int found = -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        size_t count = size / sizeof(struct kinfo_proc);
        for (size_t i = 0; i < count; i++) {
            if (strncmp(procs[i].kp_proc.p_comm, name, strlen(name)) == 0) {
                found = procs[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static void QPKillPreferences(void) {
    int pid = QPFindPID("Preferences");
    if (pid > 0) {
        if (kill(pid, SIGKILL) == 0) {
            QPLog([NSString stringWithFormat:@"KILL Preferences pid=%d OK", pid]);
            return;
        }
        QPLog([NSString stringWithFormat:@"KILL Preferences pid=%d failed errno=%d, fallback", pid, errno]);
    } else {
        QPLog(@"KILL Preferences not running (pid<0), skip");
    }
    const char *tools[] = {"/var/jb/usr/bin/killall", "/usr/bin/killall"};
    for (int i = 0; i < 2; i++) {
        if (access(tools[i], X_OK) != 0) continue;
        pid_t spid = -1;
        char *const argv[] = {(char *)tools[i], "-9", "Preferences", NULL};
        int rc = posix_spawn(&spid, tools[i], NULL, NULL, argv, environ);
        if (rc == 0) {
            QPLog([NSString stringWithFormat:@"KILL fallback %s spawned pid=%d", tools[i], spid]);
            return;
        }
        QPLog([NSString stringWithFormat:@"KILL fallback %s failed rc=%d", tools[i], rc]);
    }
    QPLog(@"KILL all failed -> continue jump anyway");
}

// ---------------- 原始 _openURL: IMP（SpringBoard 侧重开用）----------------
static IMP QPOrigOpenURL = NULL;
static BOOL QPInCompatOpen = NO;

static void QPOpenOriginal(UIApplication *app, NSURL *target, NSString *abs, NSString *tag) {
    @try {
        if (QPOrigOpenURL) {
            QPInCompatOpen = YES;
            ((void (*)(id, SEL, NSURL *))QPOrigOpenURL)(app, @selector(_openURL:), target);
            QPInCompatOpen = NO;
            QPLog([NSString stringWithFormat:@"%@ %@ done", tag, abs]);
        } else {
            if (@available(iOS 10.0, *)) {
                [[UIApplication sharedApplication] openURL:target options:@{} completionHandler:^(BOOL success) {
                    QPLog([NSString stringWithFormat:@"%@(fallback) %@ result=%@", tag, abs, success ? @"YES" : @"NO"]);
                }];
            }
        }
    } @catch (NSException *e) {
        QPInCompatOpen = NO;
        QPLog([NSString stringWithFormat:@"%@ ERROR: %@", tag, e]);
    }
}

// ---------------- 确认框（SpringBoard）----------------
static UIWindow *QPAlertWindow = nil;
static BOOL QPAlertVisible = NO;

static void QPDismissAlert(void) {
    QPAlertVisible = NO;
    if (QPAlertWindow) {
        QPAlertWindow.hidden = YES;
        QPAlertWindow.rootViewController = nil;
        QPAlertWindow = nil;
    }
}

static void QPShowConfirm(UIApplication *app, NSURL *target, NSString *abs) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (QPAlertVisible) {
                QPLog(@"ALERT SKIP (already visible)");
                return;
            }
            UIWindow *win = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
            win.windowLevel = UIWindowLevelAlert + 1;
            win.backgroundColor = [UIColor clearColor];
            UIViewController *root = [[UIViewController alloc] init];
            root.view.backgroundColor = [UIColor clearColor];
            win.rootViewController = root;
            [win makeKeyAndVisible];
            QPAlertWindow = win;
            QPAlertVisible = YES;

            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"QPSR 跳转兼容"
                message:@"QuickPrefs 需要重开「设置」才能正确跳转到目标页，是否注销设置并继续？"
                preferredStyle:UIAlertControllerStyleAlert];

            UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
                    QPDismissAlert();
                    QPLog([NSString stringWithFormat:@"ALERT CANCEL %@ -> direct open", abs]);
                    QPOpenOriginal(app, target, abs, @"DIRECT");
                }];
            UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"注销并跳转"
                style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                    QPDismissAlert();
                    QPLog([NSString stringWithFormat:@"ALERT CONFIRM %@ -> kill & reopen", abs]);
                    // 先写放行标记：reopen 后 Preferences 冷启动重发的 prefs: URL 直接放行，
                    // 避免自己的 hook 再次拦截形成死循环（反复 kill 导致闪退）。
                    QPMarkSkip();
                    QPKillPreferences();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QP_REOPEN_DELAY * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        QPOpenOriginal(app, target, abs, @"REOPEN");
                    });
                }];
            [alert addAction:cancel];
            [alert addAction:confirm];
            [root presentViewController:alert animated:YES completion:^{
                QPLog(@"ALERT SHOWN");
            }];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (QPAlertVisible) {
                    QPLog(@"ALERT TIMEOUT -> dismiss (no jump)");
                    QPDismissAlert();
                }
            });
        } @catch (NSException *e) {
            QPDismissAlert();
            QPLog([NSString stringWithFormat:@"ALERT ERROR %@ -> direct open: %@", abs, e]);
            QPOpenOriginal(app, target, abs, @"DIRECT(fallback)");
        }
    });
}

// SpringBoard 收到 Preferences 转发通知
static void QPJumpNotifyCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef userInfo) {
    @autoreleasepool {
        NSString *abs = QPReadPendingAndClear();
        if (!abs.length) {
            QPLog(@"NOTIFY recv but no pending (skip)");
            return;
        }
        NSURL *url = [NSURL URLWithString:abs];
        if (!url) {
            QPLog([NSString stringWithFormat:@"NOTIFY bad URL %@", abs]);
            return;
        }
        QPLog([NSString stringWithFormat:@"NOTIFY recv %@", abs]);
        QPShowConfirm([UIApplication sharedApplication], url, abs);
    }
}

// ---------------- Hook SpringBoard 的 _openURL:（3D Touch）----------------
%hook UIApplication
- (BOOL)_openURL:(NSURL *)url {
    if (!QPIsSpringBoard || !QPIsPrefsURL(url) || !QPEnabled() || QPInCompatOpen) {
        return %orig;
    }
    NSString *abs = [url absoluteString] ?: @"-";
    QPLog([NSString stringWithFormat:@"INTERCEPT(SB) %@", abs]);
    QPShowConfirm(self, [url copy], abs);
    return YES;
}
%end

// ---------------- Hook Preferences 的 PSURLManager（设置内跳转必经）----------------
// processURL:animated:fromSearch:withCompletion: 的原始 IMP，%ctor 里 %init 前保存。
// 不依赖 %orig（尤其不能在 dispatch_after block 里用），统一用函数指针调用。
typedef void (*QPProcessURLFn)(id, SEL, NSURL *, BOOL, BOOL, id);
static IMP QPOrigProcessURL = NULL;

static void QPCallOrigProcessURL(id self, NSURL *url, BOOL animated, BOOL fromSearch, id completion) {
    @try {
        if (QPOrigProcessURL) {
            ((QPProcessURLFn)QPOrigProcessURL)(self, @selector(processURL:animated:fromSearch:withCompletion:),
                                               url, animated, fromSearch, completion);
        }
    } @catch (NSException *e) {
        QPLog([NSString stringWithFormat:@"PSURL orig call ERROR: %@", e]);
    }
}

%hook PSURLManager
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion {
    if (!QPIsPrefs || !QPIsPrefsURL(url) || !QPEnabled()) {
        %orig;
        return;
    }
    NSString *abs = [url absoluteString] ?: @"-";
    // 本补丁自己 reopen 后的冷启动 URL：放行，避免循环拦截反复 kill 崩溃。
    if (QPSkipActive()) {
        QPLog([NSString stringWithFormat:@"SKIP(reopen) %@ -> passthrough", abs]);
        %orig;
        return;
    }
    QPLog([NSString stringWithFormat:@"INTERCEPT(PREFS-PSURL) %@", abs]);

    // 写 pending + 通知 SpringBoard；自身不杀进程、不改导航。
    QPWritePending(abs);
    QPNotifyJump();

    NSURL *target = [url copy];
    id comp = completion;
    // 超时兜底：SpringBoard 未及时处理则用原始实现放行，绝不让跳转丢失。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(QP_FORWARD_TIMEOUT * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *left = QPReadPendingAndClear();
        if (left.length) {
            QPLog([NSString stringWithFormat:@"FORWARD TIMEOUT -> %@", abs]);
            QPCallOrigProcessURL(self, target, animated, fromSearch, comp);
        }
    });
    // 本次拦截，等待用户确认
    return;
}
%end

%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        QPIsSpringBoard = [bid isEqualToString:QP_SB_BUNDLE];

        Method m = class_getInstanceMethod([UIApplication class], @selector(_openURL:));
        if (m) QPOrigOpenURL = method_getImplementation(m);

        // %init 前保存 PSURLManager 原始 IMP（Preferences 进程且类存在时）
        Class psurlCls = objc_getClass("PSURLManager");
        if (QPIsPrefs && psurlCls) {
            Method pm = class_getInstanceMethod(psurlCls, @selector(processURL:animated:fromSearch:withCompletion:));
            if (pm) QPOrigProcessURL = method_getImplementation(pm);
        }

        %init;

        if (QPIsSpringBoard) {
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            NULL, QPJumpNotifyCallback,
                                            CFSTR(QP_JUMP_NOTIFY), NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        QPLog([NSString stringWithFormat:@"CTOR QPSRCompat pid=%d bundle=%@ role=%@ enabled=%@ origIMP=%@ psurl=%@",
               getpid(), bid,
               QPIsPrefs ? @"PREFS" : (QPIsSpringBoard ? @"SB" : @"OTHER"),
               QPEnabled() ? @"YES" : @"NO",
               QPOrigOpenURL ? @"YES" : @"NO",
               QPOrigProcessURL ? @"YES" : @"NO"]);
    }
}
