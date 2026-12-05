// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（方案 A）
//
// 背景：
//   QuickPrefs 注入 SpringBoard + Preferences，用私有 URL `prefs:root=%@&path=%@`
//   经 -[UIApplication _openURL:] 跳转设置二级页；同时它 hook 3D Touch 快捷菜单
//   (activateShortcut:withBundleIdentifier:forIconView:) 发起跳转。
//   SettingsRevamp 只注入 Preferences，hook PSURLManager -processURL:animated:fromSearch:withCompletion:
//   与 PSListController/PSUIPrefsListController，对 specifiers 重新收纳分组。
//   两者都改设置导航/路由。当 Preferences 后台驻留时，导航栈已被 Revamp 重组，
//   QuickPrefs 的 path 定位失效 → 卡在设置一级页。
//
// 方案 A（本实现）：
//   不触碰任何设置内部导航/路由的 push 逻辑。只在 SpringBoard 侧拦截 QuickPrefs
//   发出的 `prefs:` 私有 URL：先弹出确认框由用户决定是否注销 Preferences，
//   用户确认后才关闭 Preferences、短暂延时，再用原始 -_openURL: 打开目标 URL，
//   让 Preferences 冷启动、导航栈全新构建，从而规避两个插件修改后的导航栈冲突。
//   用户取消则直接放行原始跳转，不做任何进程操作。
//
// 注入点取舍（详见 README 说明）：
//   * SpringBoard（本包采用）：跳转的发起方在这里，杀 Preferences 时不会误伤自身；
//     URL 由系统正常流程打开，Reload 后 Revamp 的收纳布局照常生效。
//   * Preferences（未采用）：若注入 Preferences，需在进程内杀掉自己再 reopen，
//     会导致当前调用栈被中断，且 Easy 触发循环跳转，风险高。
//
// 私有 URL 属于私有 API，苹果调整路由后可能失效，届时改 URL 拼接即可，不影响其他功能。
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

// Preferences app 的 bundle id（仅用于日志与识别）
#define QP_PREFS_BUNDLE  @"com.apple.Preferences"
// 开关保存的偏好域 / 键（与偏好设置 bundle 的 defaults/key 对应）
#define QP_DEFAULTS      @"com.netskao.qpsrcompat"
#define QP_KEY_ENABLED   @"Enabled"
// 注销后到重新打开 URL 之间的延时（秒）
#define QP_REOPEN_DELAY  0.45

@interface UIApplication (QPSRPrivate)
- (BOOL)_openURL:(NSURL *)url;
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
            } @catch (NSException *e) { /* 日志失败绝不影响功能 */ }
        }
    }
}

// ---------------- 开关 ----------------
// 读取偏好域。优先 CFPreferences（rootless-compat 会重定向到 jbroot），
// 失败则直接读两个常见 plist 路径。未设置时默认启用。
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
    return YES; // 默认启用
}

// ---------------- 查找 Preferences 进程 PID ----------------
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

// ---------------- 关闭 Preferences（多级容错） ----------------
// 无论成功与否都继续尝试跳转，绝不因 kill 失败阻断功能。
static void QPKillPreferences(void) {
    // 1) 首选：按 PID 发 SIGKILL（SpringBoard 有权杀同 uid 进程）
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

    // 2) 兜底：posix_spawn 调用 killall（rootless / roothide 路径都试）
    //    iOS SDK 没有 NSTask，用 posix_spawn 更稳；无论结果如何都继续跳转。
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

// 保存原始 -_openURL: IMP，供延时后直接调用（避免递归回到 hook）
static IMP QPOrigOpenURL = NULL;
static BOOL QPInCompatOpen = NO;

// 用原始 IMP 打开目标 URL（带递归保护）
static void QPOpenOriginal(UIApplication *app, NSURL *target, NSString *abs, NSString *tag) {
    @try {
        if (QPOrigOpenURL) {
            QPInCompatOpen = YES;
            // 私有方法返回类型在不同 iOS 版本可能是 void/BOOL，按 void 调用最安全
            ((void (*)(id, SEL, NSURL *))QPOrigOpenURL)(app, @selector(_openURL:), target);
            QPInCompatOpen = NO;
            QPLog([NSString stringWithFormat:@"%@ %@ done", tag, abs]);
        } else {
            // 极端兜底：IMP 未取到时走公开 API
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

// 承载确认框的临时 window（静态持有，避免释放；响应后立即回收）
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

// 在 SpringBoard 上弹出确认框：用户点「注销并跳转」才关设置并冷启动目标页；
// 点「取消」则直接放行原始跳转，不做任何进程操作。
static void QPShowConfirm(UIApplication *app, NSURL *target, NSString *abs) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // 已有弹窗在显示则忽略本次，防止 3D Touch 连点叠加多个弹窗
            if (QPAlertVisible) {
                QPLog(@"ALERT SKIP (already visible)");
                return;
            }

            // SpringBoard 里没有常规的 presented view controller 链，
            // 用独立 UIWindow 承载弹窗，层级置于 Alert 之上确保可见。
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
                    // 取消：不杀进程，直接走原始跳转
                    QPOpenOriginal(app, target, abs, @"DIRECT");
                }];

            UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"注销并跳转"
                style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
                    QPDismissAlert();
                    QPLog([NSString stringWithFormat:@"ALERT CONFIRM %@ -> kill & reopen", abs]);
                    // 确认：方案 A —— 关闭 Preferences，延时后冷启动目标页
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

            // 兜底：30 秒无操作自动收起弹窗并放行，避免窗口残留影响桌面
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
            // 弹窗失败时兜底放行，绝不影响用户跳转
            QPOpenOriginal(app, target, abs, @"DIRECT(fallback)");
        }
    });
}

// ---------------- Hook SpringBoard 的 URL 打开 ----------------
%hook UIApplication

- (BOOL)_openURL:(NSURL *)url {
    NSString *scheme = [[url scheme] lowercaseString];
    BOOL isPrefs = [scheme isEqualToString:@"prefs"] || [scheme isEqualToString:@"preferences"];

    // 只对 prefs: 私有 URL 且开关开启时启用兼容；其余完全走原始实现
    if (!isPrefs || !QPEnabled() || QPInCompatOpen) {
        return %orig;
    }

    NSString *abs = [url absoluteString] ?: @"-";
    QPLog([NSString stringWithFormat:@"INTERCEPT %@", abs]);

    // 方案 A（改为用户确认）：弹确认框，由用户决定是否注销设置再跳转
    UIApplication *app = self;
    NSURL *target = [url copy];
    QPShowConfirm(app, target, abs);

    // 拦截本次，后续由用户选择：确认 → 延时重开；取消 → 直接放行
    return YES;
}

%end

%ctor {
    @autoreleasepool {
        // 在 %init 安装 hook 之前保存原始 IMP
        Method m = class_getInstanceMethod([UIApplication class], @selector(_openURL:));
        if (m) QPOrigOpenURL = method_getImplementation(m);
        %init;
        QPLog([NSString stringWithFormat:@"CTOR QPSRCompat pid=%d bundle=%@ enabled=%@ origIMP=%@",
               getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-",
               QPEnabled() ? @"YES" : @"NO",
               QPOrigOpenURL ? @"YES" : @"NO"]);
    }
}
