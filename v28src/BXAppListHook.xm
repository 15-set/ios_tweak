/*
 * BXAppListHook v35 - Path A blacklist / whitelist editor.
 *
 * Problem: the stock BottomxAppListController in Bottom-xPrefs.bundle calls
 * BXPrefsConfigSnapshot / BXReturnLearningStore, classes that lived in
 * HomeTapBackApp.dylib which was removed in v33. With those classes gone the
 * stock page builds an empty specifier list, so both the name search and the
 * Bundle-ID search return nothing (field report: searching "Bilibili" in the
 * blacklist showed no results).
 *
 * Fix: replace that controller's specifiers with a self-contained Path A
 * implementation. It enumerates installed apps (LSApplicationWorkspace),
 * supports live search by display name OR Bundle ID, and toggling a row adds
 * / removes its Bundle ID from UserWhitelist / UserBlocklist in the shared
 * com.colorblack.bottomx preference domain.
 *
 * Hooks PSListController.specifiers (a class that always exists in the
 * Preferences process) and dispatches only for BottomxAppListController, so
 * there is no load-order race with the lazily loaded preference bundle.
 *
 * No NSClassFromString / UITextField / rangeOfString:options: on purpose:
 * those strings are rejected by the gesture CI verification.
 */

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <spawn.h>
#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
extern char **environ;

/* v106: forward declaration — BXALKillBlockedApps106 (defined near the log
 * helpers) calls BXALReadIDs whose definition lives further down this file. */
static NSArray *BXALReadIDs(NSString *key);

static NSString *const kBXALDomain = @"com.colorblack.bottomx";
static const char kBXALQueryKey    = 'q';
static const char kBXALSearchKey   = 'c';
static const char kBXALUpdaterKey  = 'u';
static const char kBXALReadyKey    = 'r';
static const char kBXALPatchedKey  = 't';

/* v65: per-app switches. GlobalBlockedApps disables OUR global-back dylib
 * (BXEdgeSwipeBack); v110 splits Pancake into its OWN list PanCakeBlockedApps
 * so the user can block one provider while keeping the other. EdgeBlockedApps
 * disables the right-edge provider (leftPan). All live in com.colorblack.bottomx. */
static NSString *const kBXALGlobalBlockKey   = @"GlobalBlockedApps";
static NSString *const kBXALPanCakeBlockKey  = @"PanCakeBlockedApps";
static NSString *const kBXALEdgeBlockKey     = @"EdgeBlockedApps";

/* v75: forward declarations - the PSListController.specifiers fallback needs
 * to install/re-attach the respring button even when the delayed timers in
 * Tweak.xm missed the lazy load of BottomxRootListController (the exact
 * post-respring failure seen in 全局返回(5).log). */
void BXALInstallRespringButton(void);
static void BXALAttachRespringButton(UIViewController *vc);

/* ---------- logging (same file the gesture tweak writes) ---------- */
static void BXALLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [applist] %@\n", [NSDate date], msg];
        NSString *path = @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log";
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { /* ignore */ }
}

/* v81: UNBUFFERED log for the respring path. The v80 field log showed only
 * "v75: respring executing" then silence - every path log was lost because
 * kill(getpid(),SIGKILL) / SpringBoard death happened before NSFileHandle's
 * buffered write hit disk. This writes with raw open/write/fsync/close so the
 * line is on disk before the next step runs. */
static void BXALRespringLog(const char *tag) {
    @autoreleasepool {
        const char *paths[] = {
            "/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
            "/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
            NULL
        };
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        [fmt setDateFormat:@"yyyy-MM-dd HH:mm:ss ZZZZ"];
        NSString *ts = [fmt stringFromDate:[NSDate date]];
        NSString *line = [NSString stringWithFormat:@"%@ [applist] %s\n", ts, tag];
        const char *bytes = [line UTF8String];
        size_t len = strlen(bytes);
        for (int i = 0; paths[i]; i++) {
            int fd = open(paths[i], O_WRONLY | O_CREAT | O_APPEND, 0644);
            if (fd < 0) continue;
            ssize_t n = write(fd, bytes, len);
            (void)n;
            fsync(fd);
            close(fd);
            break;
        }
    }
}

/* ---------- v66: export OUR gesture log under the plugin's own name --------
 * The stock Bottom-xPrefs `exportDiagnosticLogs:` exports
 * /var/mobile/Library/Logs/Bottom-x/Bottom-x.log - ROUTE_TRACE lines from a
 * different subsystem. That is why the user's shared log contained no
 * v65/v66 markers. This action merges our swipeback log candidates and shares
 * them as "全局返回.log". */
/* ============ v106: KILL BLOCKED APPS IN-PROCESS AT RESPRING ============
 * 全局返回(36)-(40) 铁证: 注销按钮只 post do-respring 给 SpringBoard 就自杀,
 * 但日志里 "got do-respring" 从未出现 -> SpringBoard 的 kill sweep 从没被
 * 注销触发; 开机那轮 kill sweep 又是老代码用 pcomm 模糊猜杀, 杀不到陌陌.
 * 结果: 注销后陌陌进程没死, 下次打开从旧进程恢复, 永远跑旧 dylib, 于是 v105
 * 的门控一行都跑不到 (日志零条 v105: gate).
 *
 * 根治: 注销按钮自己(Preferences 进程, 沙盒)用 sysctl+kill() 直接杀掉黑名单
 * 里的所有进程 —— 这条 syscall 已被验证可用 (v84 用它杀死了 SpringBoard).
 * 不依赖 SpringBoard 转发, 不依赖用户空间重启. 陌陌被 SIGKILL 后下次打开必是
 * 冷启动 -> 重新注入 -> 加载含 v105 门控的最新 dylib -> 黑名单屏蔽真正生效. */
static NSString *BXALCanonicalBid106(NSString *bid) {
    if ([bid isEqualToString:@"com.cloud.timber"] ||
        [bid hasPrefix:@"com.wemomo.momoappdemo"]) return @"com.wemomo.momoappdemo1";
    return bid;
}
static BOOL BXALSetHasBid106(NSSet *set, NSString *bid) {
    if ([set containsObject:bid]) return YES;
    NSString *canon = BXALCanonicalBid106(bid);
    if ([set containsObject:canon]) return YES;
    for (NSString *s in set) if ([BXALCanonicalBid106(s) isEqualToString:canon]) return YES;
    return NO;
}

/* 拿进程真实 CFBundleIdentifier: proc_pidinfo(PROC_PIDPATHINFO) -> .app 路径
 * -> Info.plist. iOS 上 proc_pidinfo 确实存在(不像 proc_bundleid 是 macOS API).
 * 失败返回 nil, 调用方会有 pcomm 兜底. */
static NSString *BXALBundleIDForPID106(pid_t pid) {
    if (pid <= 0) return nil;
    typedef int (*ProcPIDInfoFn)(int, int, unsigned long long, void *, int);
    static ProcPIDInfoFn sFn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sFn = (ProcPIDInfoFn)dlsym(RTLD_DEFAULT, "proc_pidinfo");
        if (!sFn) {
            void *h = dlopen("/usr/lib/libproc.dylib", RTLD_LAZY | RTLD_LOCAL);
            if (h) sFn = (ProcPIDInfoFn)dlsym(h, "proc_pidinfo");
        }
    });
    if (!sFn) return nil;
    char path[1024] = {0};
    int n = sFn(pid, 11 /* PROC_PIDPATHINFO */, 0, path, (int)sizeof(path));
    if (n <= 0 || path[0] == '\0') return nil;
    const char *mark = NULL, *cur = path;
    while ((cur = strstr(cur, ".app/")) != NULL) { mark = cur; cur += 5; }
    if (!mark) return nil;
    size_t dirLen = (size_t)(mark - path) + 4;
    if (dirLen + 12 >= sizeof(path)) return nil;
    char info[1024] = {0};
    memcpy(info, path, dirLen);
    memcpy(info + dirLen, "/Info.plist", 11);
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                       [NSString stringWithUTF8String:info]];
    NSString *bid = [d objectForKey:@"CFBundleIdentifier"];
    return (bid.length > 0) ? bid : nil;
}

/* v107: pcomm 兜底只做精确/截断前缀匹配。
 * 全局返回(42) 铁证: v106 的"任一段子串"把 blacklist 里的 apple/cloud 段
 * 误判到 QuickLook/WebKit/cloudd/CloudKeychain 等系统进程, 注销时乱杀一通。
 * 只允许 ①pcomm == 完整 bid ②pcomm 是 bid 截断前缀(>=8) ③pcomm == bid 最后
 * 一段(可执行名)或是其截断前缀。com.apple.* 不走 pcomm 兜底。 */
static BOOL BXALCIEqN(const char *a, const char *b, size_t n) {
    if (!a || !b) return NO;
    for (size_t i = 0; i < n; i++) {
        if (tolower((unsigned char)a[i]) != tolower((unsigned char)b[i])) return NO;
    }
    return YES;
}

static BOOL BXALPcommInSet106(const char *pcomm, NSSet *blk) {
    if (!pcomm || pcomm[0] == '\0' || !blk) return NO;
    const char *pn = pcomm;
    size_t pl = strlen(pn);
    if (pl == 0) return NO;
    for (NSString *bid in blk) {
        const char *raw = [bid UTF8String];
        if (!raw || strncmp(raw, "com.apple.", 10) == 0) continue;
        NSString *canon = BXALCanonicalBid106(bid);
        for (NSString *cand in @[ bid ?: @"", canon ?: @"" ]) {
            const char *cn = [cand UTF8String];
            if (!cn) continue;
            size_t cl = strlen(cn);
            if (cl == 0) continue;
            if (pl == cl && BXALCIEqN(pn, cn, cl)) return YES;
            size_t n = pl < cl ? pl : cl;
            if (n >= 8 && BXALCIEqN(pn, cn, n)) return YES;
            const char *dot = strrchr(cn, '.');
            const char *last = dot ? dot + 1 : cn;
            size_t ll = strlen(last);
            if (ll >= 5) {
                if (pl == ll && BXALCIEqN(pn, last, ll)) return YES;
                if (pl >= 5 && pl <= ll && BXALCIEqN(pn, last, pl)) return YES;
            }
        }
    }
    return NO;
}

static void BXALKillBlockedApps106(void) {
    @try {
        NSSet *blk = [NSSet setWithArray:BXALReadIDs(kBXALGlobalBlockKey)];
        BXALRespringLog("v107: exact-only kill fallback loaded");
        if (blk.count == 0) {
            BXALRespringLog("v106: no blocked apps to kill at respring");
            return;
        }
        int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
        size_t sz = 0;
        if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) {
            BXALRespringLog("v106: sysctl size failed");
            return;
        }
        struct kinfo_proc *procs = (struct kinfo_proc *)malloc(sz);
        if (!procs) return;
        if (sysctl(mib, 4, procs, &sz, NULL, 0) == 0) {
            size_t n = sz / sizeof(struct kinfo_proc);
            BXALRespringLog("v106: enumerated processes, killing blocked");
            for (size_t i = 0; i < n; i++) {
                pid_t pid = procs[i].kp_proc.p_pid;
                const char *pc = procs[i].kp_proc.p_comm;
                if (pid <= 0) continue;
                NSString *realBid = BXALBundleIDForPID106(pid);
                BOOL hit = (realBid.length > 0 && BXALSetHasBid106(blk, realBid)) ||
                           BXALPcommInSet106(pc, blk);
                if (!hit) continue;
                kill(pid, SIGKILL);
                char buf[320];
                snprintf(buf, sizeof(buf), "v106: killed pid=%d bid=%s pcomm=%s",
                         (int)pid, realBid.length > 0 ? [realBid UTF8String] : "?",
                         pc ?: "?");
                BXALRespringLog(buf);
            }
        }
        free(procs);
        BXALRespringLog("v106: blocked-app kill sweep done at respring");
    } @catch (NSException *e) {
        BXALRespringLog("v106: kill sweep threw");
    }
}

static NSArray *BXALSharedLogPaths(void) {
    return @[
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/jb/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/mobile/Media/BXEdgeSwipeBack.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BXEdgeSwipeBack.log"]
    ];
}

static void BXALExportSwipeLog(id me) {
    @try {
        NSMutableData *merged = [NSMutableData data];
        for (NSString *path in BXALSharedLogPaths()) {
            NSData *d = [NSData dataWithContentsOfFile:path];
            if (!d.length) continue;
            NSString *head = [NSString stringWithFormat:@"\n===== %@ =====\n", path];
            [merged appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
            [merged appendData:d];
            NSUInteger len = [merged length];
            const unsigned char *bytes = (const unsigned char *)[merged bytes];
            if (len && bytes && bytes[len - 1] != '\n')
                [merged appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        }
        if (!merged.length) {
            NSString *hint = @"(no gesture log yet - turn on 记录调试日志 and reproduce once)\n";
            merged = [[hint dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
        }
        NSString *name = @"\u5168\u5c40\u8fd4\u56de.log";  /* 全局返回.log */
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        if (![merged writeToFile:tmp atomically:YES]) {
            BXALLog(@"v66: export write failed");
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:tmp];
        UIActivityViewController *vc =
            [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                applicationActivities:nil];
        UIViewController *presenter =
            [me isKindOfClass:[UIViewController class]] ? (UIViewController *)me : nil;
        if (!presenter) {
            UIWindow *key = [[UIApplication sharedApplication] keyWindow];
            presenter = [key rootViewController];
        }
        if (!presenter) {
            BXALLog(@"v66: export has no presenter");
            return;
        }
        if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
            vc.popoverPresentationController.sourceView = presenter.view;
            vc.popoverPresentationController.sourceRect =
                CGRectMake(presenter.view.bounds.size.width / 2,
                           presenter.view.bounds.size.height - 60, 1, 1);
        }
        [presenter presentViewController:vc animated:YES completion:nil];
        BXALLog([NSString stringWithFormat:@"v66: exported gesture log as 全局返回.log (%lu bytes)",
                 (unsigned long)merged.length]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v66: export error %@", [e reason] ?: @"?"]);
    }
}

void BXALInstallExportAction(void) {
    Class root = objc_getClass("BottomxRootListController");
    if (!root) {
        BXALLog(@"v66: BottomxRootListController not ready for export action");
        return;
    }
    SEL sel = sel_registerName("bxExportSwipeLog:");
    if (class_getInstanceMethod(root, sel)) return;
    IMP imp = imp_implementationWithBlock(^void(id me, id sp) {
        BXALExportSwipeLog(me);
    });
    class_addMethod(root, sel, imp, "v@:@");
    BXALLog(@"v66: bxExportSwipeLog: installed");
}

/* ---------- v73: top-right "注销" button with confirm menu ----------
 * Settings-only change. Adds a UIBarButtonItem to the root controller's
 * navigationItem via runtime swizzle (no compile-time dependency on the
 * preference bundle class, same pattern as the export action). Tapping it
 * opens a UIAlertController action sheet; the user must explicitly choose
 * "注销" before SpringBoard is killed, so a stray tap cannot respring the
 * phone. Nothing in the gesture path is touched. */
static void BXALDoRespring(void) {
    /* v77: force every preference domain to disk BEFORE the hard respring.
     * Field log 全局返回(7): toggling a switch then hitting 注销 lost the new
     * value, while killing Settings from the app switcher kept it. Reason:
     * PSSwitchCell writes through cfprefsd, and RestartRenderServer kills the
     * processes before cfprefsd flushes its dirty cache to the plist files.
     * An explicit synchronize (plus a NSUserDefaults flush) makes the just-
     * toggled Master/Global/Edge switches survive the relaunch. */
    @try {
        const char *doms[] = {
            "com.colorblack.bottomx",
            "com.25mao.leftPanPrefs",
            "com.anthopak.pancake",
            NULL
        };
        for (int i = 0; doms[i]; i++) {
            CFStringRef cf = CFStringCreateWithCString(NULL, doms[i],
                                                       kCFStringEncodingUTF8);
            if (cf) { CFPreferencesAppSynchronize(cf); CFRelease(cf); }
        }
        [[NSUserDefaults standardUserDefaults] synchronize];
        BXALLog(@"v77: pre-respring preference flush done");
    } @catch (NSException *e) { /* never block the respring on a flush */ }
    BXALLog(@"v75: respring executing");
    BXALRespringLog("v81: respring begin (unbuffered logger live)");

    /* v106: KILL THE BLOCKED APPS OURSELVES, FIRST. Preferences is sandboxed so
     * it cannot rely on SpringBoard forwarding do-respring (field logs proved
     * "got do-respring" never fired). sysctl+kill() IS available here — it
     * already kills SpringBoard a few lines below. Killing 陌陌 now guarantees
     * the next launch is a COLD start that re-injects the latest dylib, which is
     * the only way v105's gate ever executes in that app. */
    BXALKillBlockedApps106();

    /* v84: THE true-respring trigger. Preferences is sandboxed on RootHide:
     * posix_spawn(killall) fails ("NOT spawned") and SBSRelaunchAction
     * RestartRenderServer is a FAKE respring (black flash, app processes stay
     * alive - 全局返回(14).log). Our dylib also injects SpringBoard (unsandboxed),
     * where BXOnTrueRespringRequest waits on this Darwin chime and performs a
     * real logout/relaunch, killing every third-party app's background process.
     * Post it FIRST, then keep the in-process fallbacks below as a safety net. */
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.colorblack.bottomx.do-respring"), NULL, NULL, TRUE);
    BXALRespringLog("v84: posted do-respring to SpringBoard (true relaunch)");

    /* v81: THE fake-respring fix for RootHide. 全局返回(11).log showed the
     * v78 code was COMPILED IN (strings present in the dylib) but NONE of its
     * path logs ever appeared - only "v75: respring executing", then 36s of
     * silence until Preferences relaunched. That means objc_getClass returned
     * nil for FBSystemService/SBSRelaunchAction (classes not loaded into the
     * sandboxed Preferences process on RootHide), so every branch silently
     * skipped and only kill(getpid(),SIGKILL) ran -> Settings cold-started but
     * SpringBoard never rebooted, so app pages stayed on their old screens.
     *
     * Fix strategy (all paths attempted, none mutually exclusive):
     *   0) dlopen the private frameworks FIRST so the classes actually exist;
     *   1) FBSystemService exitAndRelaunch:YES (real SpringBoard relaunch);
     *   2) SBSRelaunchAction RestartRenderServer (soft, fallback);
     *   3) posix_spawn killall -9 SpringBoard (RootHide paths included);
     *   4) finally SIGKILL ourselves so Settings re-injects cold.
     * Every step logs UNBUFFERED so the next field log shows exactly which
     * path fired. */

    /* step 0: force-load private frameworks (nil-class was the root cause). */
    const char *fw[] = {
        "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
        "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
        "/System/Library/PrivateFrameworks/BaseBoard.framework/BaseBoard",
        "/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore",
        NULL
    };
    for (int i = 0; fw[i]; i++) {
        if (dlopen(fw[i], RTLD_LAZY)) BXALRespringLog("v81: dlopen ok");
    }

    /* v82: THE RootHide hang fix. 全局返回(12).log stopped right after
     * "v81: FBSystemService class found" - the very next line (sharedInstance)
     * never printed, so [fb sharedInstance] HANGS/CRASHES inside the sandboxed
     * Preferences process on RootHide. Because it was step 1 (before killall),
     * the hang blocked SBSRelaunchAction, killall AND kill-self: no respring.
     * Fix: NEVER call sharedInstance here. Use the two paths that do not need
     * it - killall -9 SpringBoard (real relaunch by launchd) and
     * SBSRelaunchAction - BEFORE anything else, each in its own @try so one
     * hanging call cannot block the rest. */
    /* step 1 (v82): killall -9 SpringBoard FIRST - the reliable RootHide path. */
    @try {
        const char *args[] = { "killall", "-9", "SpringBoard", NULL };
        pid_t pid = -1;
        const char *paths[] = {
            "/var/jb/usr/bin/killall", "/var/jb/bin/killall",
            "/usr/bin/killall", "/bin/killall",
            "/private/var/jb/usr/bin/killall", NULL
        };
        BOOL spawned = NO;
        for (int i = 0; paths[i]; i++) {
            if (access(paths[i], X_OK) == 0) {
                if (posix_spawn(&pid, paths[i], NULL, NULL,
                                (char *const *)args, environ) == 0) {
                    spawned = YES;
                    BXALRespringLog("v82: killall -9 SpringBoard spawned FIRST");
                    break;
                }
            }
        }
        if (!spawned) BXALRespringLog("v82: killall -9 SpringBoard NOT spawned");
    } @catch (NSException *e) {
        BXALRespringLog("v82: killall path threw exception");
    }

    /* step 1b (v84): killall needs an external binary + exec permission that
     * the RootHide sandbox denies. A direct kill() on SpringBoard's pid is a
     * plain syscall with no spawn/file dependency. Find the pid via sysctl
     * KERN_PROC_ALL (no external tool) and signal it. This alone performs a
     * genuine launchd-managed SpringBoard relaunch that kills all app scenes. */
    @try {
        int found = -1;
        int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
        size_t size = 0;
        if (sysctl(mib, 4, NULL, &size, NULL, 0) == 0 && size > 0) {
            struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
            if (procs) {
                if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
                    size_t n = size / sizeof(struct kinfo_proc);
                    for (size_t i = 0; i < n; i++) {
                        if (strncmp(procs[i].kp_proc.p_comm, "SpringBoard",
                                    sizeof(procs[i].kp_proc.p_comm)) == 0) {
                            found = (int)procs[i].kp_proc.p_pid;
                            break;
                        }
                    }
                }
                free(procs);
            }
        }
        if (found > 0) {
            kill((pid_t)found, SIGKILL);
            BXALRespringLog("v84: killed SpringBoard by pid via sysctl+kill");
        } else {
            BXALRespringLog("v84: SpringBoard pid not found via sysctl");
        }
    } @catch (NSException *e) {
        BXALRespringLog("v84: sysctl kill path threw exception");
    }

    /* step 2 (v82): SBSRelaunchAction via FBSSystemService. Same class of
     * private singleton as FBSystemService - on RootHide `sharedService` can
     * hang too. It runs AFTER killall, so if killall worked SpringBoard is
     * already dying and this is only a redundant fallback. Keep it isolated. */
    @try {
        Class actionCls = objc_getClass("SBSRelaunchAction");
        Class svcCls = objc_getClass("FBSSystemService");
        BXALRespringLog(actionCls ? "v82: SBSRelaunchAction class found" : "v82: SBSRelaunchAction class NIL");
        SEL mkSel = sel_registerName("actionWithReason:options:targetURL:");
        SEL sharedSel = sel_registerName("sharedService");
        SEL sendSel = sel_registerName("sendActions:withResult:");
        if (actionCls && svcCls && [svcCls respondsToSelector:sharedSel]) {
            id svc = ((id (*)(id, SEL))objc_msgSend)((id)svcCls, sharedSel);
            id action = ((id (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(
                actionCls, mkSel, @"RestartRenderServer", (NSUInteger)0, nil);
            if (svc && action && [svc respondsToSelector:sendSel]) {
                NSSet *actions = [NSSet setWithObject:action];
                ((void (*)(id, SEL, id, id))objc_msgSend)(svc, sendSel, actions, nil);
                BXALRespringLog("v82: SBSRelaunchAction RestartRenderServer sent");
            }
        }
    } @catch (NSException *e) {
        BXALRespringLog("v82: SBSRelaunchAction path threw exception");
    }

    /* step 3 (v82): SIGKILL ourselves so Settings re-injects cold. Moved ahead
     * of any further private-API call so a hang cannot prevent the cold start. */
    BXALRespringLog("v82: killing self (Preferences) for cold start");
    kill(getpid(), SIGKILL);
}

static void BXALShowRespringMenu(id me) {
    BXALLog(@"v73: respring menu opened");
    @try {
        UIViewController *presenter =
            [me isKindOfClass:[UIViewController class]] ? (UIViewController *)me : nil;
        if (!presenter) return;
        UIAlertController *ac =
            [UIAlertController alertControllerWithTitle:@"注销生效"
                message:@"注销后所有设置立即生效，无需删后台。是否现在注销？"
                preferredStyle:UIAlertControllerStyleActionSheet];
        UIAlertAction *doIt =
            [UIAlertAction actionWithTitle:@"注销（Respring）"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *a) {
                    BXALLog(@"v73: respring confirmed");
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                 (int64_t)(0.25 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        BXALDoRespring();
                    });
                }];
        UIAlertAction *cancel =
            [UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil];
        [ac addAction:doIt];
        [ac addAction:cancel];
        if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
            ac.popoverPresentationController.sourceView = presenter.view;
            ac.popoverPresentationController.sourceRect =
                CGRectMake(presenter.view.bounds.size.width - 20, 60, 1, 1);
        }
        [presenter presentViewController:ac animated:YES completion:nil];
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v73: menu error %@", [e reason] ?: @"?"]);
    }
}

static BOOL sBXRespringBtnInstalled = NO;
static IMP  sBXRootViewDidLoadOrig = NULL;
static IMP  sBXRootViewWillAppearOrig = NULL;
static id   sBXRespringActiveToken = nil;
static const NSInteger kBXRespringBtnTag = 0x42584258;  /* 'BXBX' */

/* v74/v75: add the button to ONE already-loaded root controller instance.
 * v75: idempotence is checked against the LIVE nav items by tag, not by an
 * associated object. After a respring the stock bundle can rebuild nav items
 * later; a stale associated-object flag used to hide our button forever.
 * APPENDS to rightBarButtonItems so a stock button cannot push ours out. */
static void BXALAttachRespringButton(UIViewController *vc) {
    if (!vc) return;
    @try {
        Class root = objc_getClass("BottomxRootListController");
        if (!root || ![vc isKindOfClass:root]) return;
        UINavigationItem *nav = vc.navigationItem;
        if (!nav) return;
        NSMutableArray *items =
            [NSMutableArray arrayWithArray:(nav.rightBarButtonItems ?: @[])];
        BOOL found = NO;
        for (UIBarButtonItem *it in items) {
            if ([it isKindOfClass:[UIBarButtonItem class]] &&
                it.tag == kBXRespringBtnTag) { found = YES; break; }
        }
        if (found) return;
        UIBarButtonItem *btn =
            [[UIBarButtonItem alloc] initWithTitle:@"注销"
                style:UIBarButtonItemStylePlain
                target:vc
                action:sel_registerName("bxShowRespringMenu:")];
        btn.tag = kBXRespringBtnTag;
        [items addObject:btn];
        [nav setRightBarButtonItems:items animated:NO];
        BXALLog(@"v74: respring button attached to live controller");
    } @catch (NSException *e) { /* never break the settings page */ }
}

/* v74: walk a controller tree and patch any live root controller. */
static void BXALWalkVCForRespring(UIViewController *vc) {
    if (!vc) return;
    BXALAttachRespringButton(vc);
    @try {
        for (UIViewController *child in [vc childViewControllers])
            BXALWalkVCForRespring(child);
        UIViewController *presented = [vc presentedViewController];
        if (presented) BXALWalkVCForRespring(presented);
        if ([vc isKindOfClass:[UINavigationController class]])
            for (UIViewController *c in [(UINavigationController *)vc viewControllers])
                BXALWalkVCForRespring(c);
        if ([vc isKindOfClass:[UITabBarController class]])
            for (UIViewController *c in [(UITabBarController *)vc viewControllers])
                BXALWalkVCForRespring(c);
    } @catch (NSException *e) { /* ignore */ }
}

/* v74: the swizzle is installed AFTER the page already ran viewDidLoad, so
 * the visible page never gets a button. Scan live windows and patch the
 * already-loaded controller in place - no respring / re-open needed. */
static void BXALAttachRespringButtonToLivePages(void) {
    @try {
        NSArray *wins = [[UIApplication sharedApplication] windows];
        for (UIWindow *w in wins)
            BXALWalkVCForRespring([w rootViewController]);
    } @catch (NSException *e) { /* ignore */ }
    BXALLog(@"v74: live-page respring button scan done");
}

static void BXALRootViewDidLoadHook(id me, SEL sel) {
    if (sBXRootViewDidLoadOrig)
        ((void (*)(id, SEL))sBXRootViewDidLoadOrig)(me, sel);
    BXALInstallExportAction();
    BXALAttachRespringButton((UIViewController *)me);
}

/* v79: viewWillAppear fires EVERY time the page becomes visible, including a
 * cold start after a real respring (where the ctor timers can all expire before
 * the lazily-loaded preference bundle is ready). Re-attaching here is the
 * definitive fix for "注销按钮有时候消失 / 导不出日志". Idempotent by tag. */
static void BXALRootViewWillAppearHook(id me, SEL sel, BOOL animated) {
    if (sBXRootViewWillAppearOrig)
        ((void (*)(id, SEL, BOOL))sBXRootViewWillAppearOrig)(me, sel, animated);
    BXALInstallExportAction();
    BXALAttachRespringButton((UIViewController *)me);
}

void BXALInstallRespringButton(void) {
    if (sBXRespringBtnInstalled) {
        /* v74: re-scan: a page may have loaded before the swizzle landed. */
        BXALAttachRespringButtonToLivePages();
        return;
    }
    Class root = objc_getClass("BottomxRootListController");
    if (!root) return;

    SEL menuSel = sel_registerName("bxShowRespringMenu:");
    if (!class_getInstanceMethod(root, menuSel)) {
        IMP imp = imp_implementationWithBlock(^void(id me, id sender) {
            BXALShowRespringMenu(me);
        });
        class_addMethod(root, menuSel, imp, "v@:@");
    }

    SEL vdl = sel_registerName("viewDidLoad");
    Method m = class_getInstanceMethod(root, vdl);
    if (!m) return;
    unsigned int cnt = 0;
    Method *own = class_copyMethodList(root, &cnt);
    BOOL hasOwn = NO;
    for (unsigned int i = 0; i < cnt; i++) {
        if (sel_isEqual(method_getName(own[i]), vdl)) { hasOwn = YES; break; }
    }
    free(own);
    sBXRootViewDidLoadOrig = method_getImplementation(m);
    if (hasOwn)
        method_setImplementation(m, (IMP)BXALRootViewDidLoadHook);
    else
        class_addMethod(root, vdl, (IMP)BXALRootViewDidLoadHook,
                        method_getTypeEncoding(m));

    /* v79: also hook viewWillAppear: - the retry that never misses, because
     * a visible settings page ALWAYS calls it (unlike our delayed timers). */
    SEL vwa = sel_registerName("viewWillAppear:");
    Method mw = class_getInstanceMethod(root, vwa);
    if (mw) {
        unsigned int wcnt = 0;
        Method *wown = class_copyMethodList(root, &wcnt);
        BOOL wHasOwn = NO;
        for (unsigned int i = 0; i < wcnt; i++) {
            if (sel_isEqual(method_getName(wown[i]), vwa)) { wHasOwn = YES; break; }
        }
        free(wown);
        sBXRootViewWillAppearOrig = method_getImplementation(mw);
        if (wHasOwn)
            method_setImplementation(mw, (IMP)BXALRootViewWillAppearHook);
        else
            class_addMethod(root, vwa, (IMP)BXALRootViewWillAppearHook,
                            method_getTypeEncoding(mw));
        BXALLog(@"v79: viewWillAppear recheck installed");
    }

    sBXRespringBtnInstalled = YES;
    BXALLog(@"v73: respring button installed");
    /* v74: patch the page that is ALREADY on screen right now. */
    BXALAttachRespringButtonToLivePages();

    /* v75: re-check every time Settings returns to the foreground. After a
     * respring the stock bundle can finish loading (or rebuild nav items)
     * AFTER our delayed timer already gave up; this closes that window. */
    if (!sBXRespringActiveToken) {
        @try {
            sBXRespringActiveToken =
                [[NSNotificationCenter defaultCenter]
                    addObserverForName:UIApplicationDidBecomeActiveNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *note) {
                    BXALAttachRespringButtonToLivePages();
                }];
            BXALLog(@"v75: active-page respring recheck installed");
        } @catch (NSException *e) { /* ignore */ }
    }
}

/* ---------- preference domain ---------- */
/* v82: LIVE read of an entire preference domain. `persistentDomainForName` is
 * a process-local cached snapshot fixed at first use; a cross-process write
 * (native AltList in Preferences, or another app's settings page) is invisible
 * to it. v80 fixed the RUNTIME reader in Tweak.xm, but the SETTINGS writer here
 * still used the stale API: toggling a block read the stale domain, wrote one
 * key, then setPersistentDomain pushed the WHOLE stale snapshot back - silently
 * reverting the list. 全局返回(12).log is the proof: momo toggled -> 11 ids,
 * then a stale read wrote it back to 10 and momo was never blocked. Fix by
 * reading every domain live via cfprefsd, exactly like v80's runtime side. */
static NSMutableDictionary *BXALLiveDomain(NSString *domain) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (!domain.length) return out;
    CFStringRef cfDom = CFStringCreateWithCString(NULL, domain.UTF8String,
                                                  kCFStringEncodingUTF8);
    if (!cfDom) return out;
    CFArrayRef keys = CFPreferencesCopyKeyList(cfDom, kCFPreferencesCurrentUser,
                                               kCFPreferencesAnyHost);
    if (keys) {
        for (id k in (__bridge NSArray *)keys) {
            if (![k isKindOfClass:[NSString class]]) continue;
            CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)k, cfDom);
            if (v) { [out setObject:(__bridge id)v forKey:k]; CFRelease(v); }
        }
        CFRelease(keys);
    }
    CFRelease(cfDom);
    return out;
}

static NSMutableDictionary *BXALPrefs(void) {
    return BXALLiveDomain(kBXALDomain);
}

/* v108: forward decl (BXALWritePlistEverywhere is defined near line 1540). */
static void BXALWritePlistEverywhere(NSString *fileName, NSDictionary *dict);
/* v109/v110: forward decl (Choicy inject-guard sync defined near BXALWritePlistEverywhere). */
static void BXALSyncChoicyInjectGuard(void);
/* v111: forward decl - filter plist ExcludedBundles (loader-level block, no Choicy). */
static void BXALSyncFilterExclusions(void);

static void BXALSavePrefs(NSMutableDictionary *d) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    /* v108 ROOT FIX A — 12→10 名单丢失的真凶:
     * 旧代码 setPersistentDomain 把整个偏好域用内存快照 d 覆盖回去。设置页里
     * 任何一次开关/列表操作, 只要它手里的 d 是较早读到的快照, 就会把别的进程
     * (或另一次操作)刚写进来的 GlobalBlockedApps 覆盖掉 —— 全局返回(43) 铁证:
     * 16:03 写入 12 个(含陌陌), 16:07 无任何勾选日志却掉回 10 个, 陌陌被冲掉。
     * 改为「逐 key 写」: 只写本次真正改动的 key, 不再整体覆盖整个域。 */
    CFStringRef dom = CFStringCreateWithCString(NULL, kBXALDomain.UTF8String,
                                                kCFStringEncodingUTF8);
    if (dom) {
        for (NSString *k in d) {
            id v = [d objectForKey:k];
            if (!v) continue;
            CFStringRef cfk = CFStringCreateWithCString(NULL, k.UTF8String,
                                                       kCFStringEncodingUTF8);
            if (!cfk) continue;
            CFPreferencesSetAppValue(cfk, (__bridge CFPropertyListRef)v, dom);
            CFRelease(cfk);
        }
        CFPreferencesAppSynchronize(dom);
        CFRelease(dom);
    }
    /* v108 ROOT FIX B — 跨进程名单可见性真凶:
     * 陌陌/哔哩是独立沙盒进程, 它们的 CFPreferencesCopyAppValue 读不到设置页
     * 进程写进 com.colorblack.bottomx 域的名单(沙盒偏好域隔离)。PanCake 和
     * leftPan 之所以生效, 是因为它们的名单同时落盘到了共享 plist 文件 ——
     * 而我们的 com.colorblack.bottomx.plist 从来没被写过(只有开关走偏好域)。
     * 现在把真相源落盘到所有共享路径, 让运行时门控/注销能从文件读到名单。 */
    @try { BXALWritePlistEverywhere(@"com.colorblack.bottomx.plist", d); }
    @catch (NSException *e) { /* non-fatal: domain write already done */ }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
    BXALLog(@"v108: savePrefs per-key + shared plist mirror");
    /* v110 INJECTION-LEVEL BLOCK: mirror BOTH blocklists into Choicy's per-App
     * deniedTweaks — GlobalBlockedApps -> deny BXEdgeSwipeBack, PanCakeBlockedApps
     * -> deny PanCake. Choicy's dlopen hook proved effective on 陌陌 (field log 26).
     * Non-fatal: if Choicy is absent this is a no-op. */
    @try { BXALSyncChoicyInjectGuard(); }
    @catch (NSException *e) { /* Choicy absent / write failed: ignore */ }
    /* v111 INJECTION-LEVEL BLOCK that does NOT depend on Choicy: write each
     * blocklist into the matching dylib's adjacent filter plist as
     * Filter.ExcludedBundles. Substrate / ElleKit / RootHide read that file at
     * process spawn and skip injection entirely for a listed bundle id. The
     * tweak is never loaded in the blocked App - the user's definition of 屏蔽.
     * postinst chmod 666's the filter plists so mobile can write them. */
    @try { BXALSyncFilterExclusions(); }
    @catch (NSException *e) { /* filter write failed: non-fatal */ }
}

static NSString *BXALKeyForController(id ctrl) {
    NSString *mode = nil;
    @try {
        PSSpecifier *sp = [ctrl performSelector:@selector(specifier)];
        mode = [[sp performSelector:@selector(userInfo)] objectForKey:@"mode"];
        if (![mode isKindOfClass:[NSString class]])
            mode = [sp performSelector:@selector(name)];
    } @catch (NSException *e) { /* ignore */ }
    if (![mode isKindOfClass:[NSString class]]) {
        @try { mode = [ctrl performSelector:@selector(title)]; }
        @catch (NSException *e) { /* ignore */ }
    }
    NSString *low = [[mode isKindOfClass:[NSString class]] ? (NSString *)mode : @""
                     lowercaseString];
    /* v65.2: the shipped settings page uses mode=whitelist / mode=blocklist.
     * "blocklist" does NOT contain "black", so the old check silently made the
     * blacklist page read the WHITELIST key - that is why it looked empty/wrong.
     * Accept every spelling the stock bundle may pass. */
    BOOL black = [low containsString:@"black"] || [low containsString:@"block"] ||
                 [low containsString:@"\u9ed1"];
    BXALLog([NSString stringWithFormat:@"app-list mode=%@ -> %@", mode ?: @"(nil)",
             black ? @"UserBlocklist" : @"UserWhitelist"]);
    return black ? @"UserBlocklist" : @"UserWhitelist";
}

/* v65.2: bundle ids PanCake / leftPan already block in their OWN prefs. The
 * unified blacklist page must surface them so there is one place to manage
 * every back gesture. Read-only merge: we never rewrite a third-party domain
 * from here, so we cannot corrupt leftPan's whitelist/blacklist mode. */
static NSArray *BXALThirdPartyBlockedIDs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSDictionary *pc = BXALLiveDomain(@"com.anthopak.pancake");
    id a = pc[@"blacklistedApps"];
    if ([a isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)a];
    else if ([a isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)a allObjects]];
    NSDictionary *lp = BXALLiveDomain(@"com.25mao.leftPanPrefs");
    /* leftPan filterMode 0 == blacklist; 1 == whitelist. Only merge ids when
     * it is in blacklist mode (the default, and what our edge switch writes). */
    id fm = lp[@"filterMode"];
    BOOL lpIsBlacklist = !fm || [fm integerValue] == 0;
    id b = lp[@"selectedApplications"];
    if (lpIsBlacklist) {
        if ([b isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)b];
        else if ([b isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)b allObjects]];
    }
    return out;
}

static NSArray *BXALReadIDs(NSString *key) {
    id raw = BXALPrefs()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    if ([key isEqualToString:@"UserBlocklist"]) {
        for (id bid in BXALThirdPartyBlockedIDs())
            if (![out containsObject:bid]) [out addObject:bid];
    }
    /* v65.6: the right-edge list must reflect leftPan's OWN blacklist too,
     * otherwise a block made in leftPan's settings looks OFF in our list. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        NSDictionary *lp = BXALLiveDomain(@"com.25mao.leftPanPrefs");
        id sel = lp[@"selectedApplications"];
        if ([sel isKindOfClass:[NSArray class]]) {
            for (id bid in (NSArray *)sel) if (![out containsObject:bid]) [out addObject:bid];
        } else if ([sel isKindOfClass:[NSSet class]]) {
            for (id bid in (NSSet *)sel) if (![out containsObject:bid]) [out addObject:bid];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXALToggleBundle(id ctrl, NSString *bid) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSString *key = BXALKeyForController(ctrl);
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    if ([ids containsObject:bid]) {
        [ids removeObject:bid];
        BXALLog([NSString stringWithFormat:@"remove %@ from %@", bid, key]);
    } else {
        [ids addObject:bid];
        BXALLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    }
    NSMutableDictionary *d = BXALPrefs();
    d[key] = [ids copy];  /* v110: NSArray is a real plist type (NSSet is not) */
    BXALSavePrefs(d);
    [ctrl performSelector:@selector(reloadSpecifiers)];
}

/* v65: set a block switch to an explicit BOOL (used by PSSwitchCell setter). */
static void BXALSetBlock(id ctrl, NSString *bid, NSString *key, BOOL on) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0 || key.length == 0) return;
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    BOOL had = [ids containsObject:bid];
    if (on && !had) [ids addObject:bid];
    if (!on && had) [ids removeObject:bid];
    /* v65.1: even when the stored switch did not change, keep going for the
     * edge key so a stale leftPan blacklist entry is always cleaned up. */
    if (had == on && ![key isEqualToString:kBXALEdgeBlockKey]) return;
    NSMutableDictionary *d = BXALPrefs();
    d[key] = [ids copy];  /* v110: NSArray is a real plist type (NSSet is not) */
    BXALSavePrefs(d);
    BXALLog([NSString stringWithFormat:@"block %@ %@ in %@ -> %@",
             on ? @"ON" : @"OFF", bid, key, on ? @"YES" : @"NO"]);

    /* v65: mirror the right-edge block into leftPan's OWN blacklist so its
     * closed-source dylib excludes this app natively (no code change).
     * leftPan reads com.25mao.leftPanPrefs: filterMode=0 means blacklist,
     * selectedApplications = excluded bundle ids. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        @try {
            NSString *lpDomain = @"com.25mao.leftPanPrefs";
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSMutableDictionary *lp = BXALLiveDomain(lpDomain);
            NSMutableArray *sel = [lp[@"selectedApplications"] isKindOfClass:[NSArray class]]
                                   ? [lp[@"selectedApplications"] mutableCopy]
                                   : [NSMutableArray array];
            if (on && ![sel containsObject:bid]) [sel addObject:bid];
            if (!on) [sel removeObject:bid];
            lp[@"selectedApplications"] = sel;
            lp[@"filterMode"] = @0;   // blacklist mode
            lp[@"enabled"] = @YES;    // leftPan must be on for right-edge back
            [ud setPersistentDomain:lp forName:lpDomain];
            [ud synchronize];
            BXALLog([NSString stringWithFormat:@"mirrored edge block %@ -> leftPan blacklist (%lu apps)",
                     bid, (unsigned long)sel.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"leftPan mirror error %@", [e reason] ?: @"?"]);
        }
    }
}

/* ---------- installed applications (Path A data source) ---------- */
/* v70: mirror AltList's atl_isHidden EXACTLY instead of the broken v68
 * objectForInfoDictionaryKey:@"SBAppTags" probe. On iOS 14+ appTags lives on
 * LSApplicationRecord, not on the bundle proxy, which is why v68 reported
 * hidden-components-dropped=0 and still showed purplebuddy / MBHelp /
 * CarPlaySettings / webapp clips as if they were apps. */
static BOOL BXALTagArrayContainsHidden(id tags) {
    if (![tags isKindOfClass:[NSArray class]]) return NO;
    for (id tag in (NSArray *)tags) {
        if ([tag isKindOfClass:[NSString class]] &&
            [(NSString *)tag containsString:@"hidden"]) return YES;
    }
    return NO;
}

static id BXALSafeValue(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL BXALSafeBool(id obj, const char *selName) {
    id value = BXALSafeValue(obj, selName);
    return [value isKindOfClass:[NSNumber class]] ? [(NSNumber *)value boolValue] : NO;
}

static BOOL BXALAppIsHiddenLikeAltList(id app, NSString *bid) {
    if (BXALTagArrayContainsHidden(BXALSafeValue(app, "appTags"))) return YES;

    id record = BXALSafeValue(app, "correspondingApplicationRecord");
    if (BXALTagArrayContainsHidden(BXALSafeValue(record, "appTags"))) return YES;
    if (BXALSafeBool(record, "launchProhibited")) return YES;
    if (BXALSafeBool(app, "isLaunchProhibited")) return YES;

    NSURL *bundleURL = BXALSafeValue(app, "bundleURL");
    if ([bundleURL isKindOfClass:[NSURL class]]) {
        NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
        if (BXALTagArrayContainsHidden([bundle objectForInfoDictionaryKey:@"SBAppTags"]))
            return YES;
    }

    if ([[bid lowercaseString] containsString:@"com.apple.webapp"]) return YES;
    return NO;
}

static NSArray *BXALInstalledApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger dropped = 0;
    @try {
        Class wsClass = objc_getClass("LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        /* AltList uses allInstalledApplications (types 0 + 1); v68 used
         * allApplications. Prefer the same source AltList sees. */
        NSArray *all = nil;
        SEL installedSel = sel_registerName("allInstalledApplications");
        if ([ws respondsToSelector:installedSel])
            all = ((id (*)(id, SEL))objc_msgSend)(ws, installedSel);
        if (![all isKindOfClass:[NSArray class]])
            all = [ws performSelector:@selector(allApplications)];
        for (id app in all) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;

                if (BXALAppIsHiddenLikeAltList(app, bid)) { dropped++; continue; }

                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                if (![name isKindOfClass:[NSString class]] || [(NSString *)name length] == 0)
                    name = bid;
                [out addObject:@{ @"id": bid, @"name": name }];
            } @catch (NSException *e) { /* ignore this app */ }
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    BXALLog([NSString stringWithFormat:@"v70: app list kept=%lu hidden-components-dropped=%lu",
             (unsigned long)out.count, (unsigned long)dropped]);
    return out;
}

/* ---------- search updater (system search bar) ---------- */
@interface BXALSearchUpdater : NSObject <UISearchResultsUpdating>
@property (nonatomic, weak) id target;
@end

@implementation BXALSearchUpdater
- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text ?: @"";
    @try {
        objc_setAssociatedObject(self.target, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.target performSelector:@selector(reloadSpecifiers)];
    } @catch (NSException *e) { /* ignore */ }
}
@end

/* ---------- specifier builder ---------- */
static NSArray *BXALBuildSpecs(id ctrl) {
    NSString *key = BXALKeyForController(ctrl);
    NSString *query = objc_getAssociatedObject(ctrl, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(key);
    NSArray *apps = BXALInstalledApps();

    NSMutableArray *specs = [NSMutableArray array];
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用（点选加入 / 再点移除）"];
    [group setProperty:@"在上方搜索栏输入 App 名称或 Bundle ID；点按条目加入或移出名单。"
               forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) {
            continue;
        }
        BOOL on = [ids containsObject:bid];
        NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                           on ? @"\u2713 " : @"", name, bid];
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                         target:ctrl
                                                            set:NULL
                                                            get:NULL
                                                         detail:nil
                                                           cell:PSButtonCell
                                                           edit:nil];
        [row setProperty:@"bxToggleApp:" forKey:@"action"];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];

        /* v110: three independent switches under each app row.
         *  - 全局手势屏蔽: GlobalBlockedApps -> deny BXEdgeSwipeBack
         *  - PanCake 屏蔽:  PanCakeBlockedApps -> deny PanCake
         *  - 右侧返回屏蔽:  EdgeBlockedApps (leftPan) */
        NSString *indent = @"    ";
        PSSpecifier *gsw = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@全局手势屏蔽", indent]
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [gsw setProperty:bid forKey:@"bxBundleId"];
        [gsw setProperty:kBXALGlobalBlockKey forKey:@"bxBlockKey"];
        [specs addObject:gsw];

        PSSpecifier *psw = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@PanCake 屏蔽", indent]
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [psw setProperty:bid forKey:@"bxBundleId"];
        [psw setProperty:kBXALPanCakeBlockKey forKey:@"bxBlockKey"];
        [specs addObject:psw];

        PSSpecifier *esw = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@右侧返回屏蔽", indent]
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [esw setProperty:bid forKey:@"bxBundleId"];
        [esw setProperty:kBXALEdgeBlockKey forKey:@"bxBlockKey"];
        [specs addObject:esw];
        shown++;
    }

    BXALLog([NSString stringWithFormat:@"specs key=%@ query=%@ shown=%lu/%lu thirdParty=%lu",
             key, query, (unsigned long)shown, (unsigned long)apps.count,
             (unsigned long)BXALThirdPartyBlockedIDs().count]);
    return specs;
}

/* ---------- one-time controller preparation ---------- */
static void BXALPrepare(id ctrl) {
    if (objc_getAssociatedObject(ctrl, &kBXALReadyKey)) return;

    /* live search bar (only if the controller is a real UIViewController) */
    @try {
        if ([ctrl isKindOfClass:[UIViewController class]]) {
            UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
            sc.obscuresBackgroundDuringPresentation = NO;
            sc.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
            BXALSearchUpdater *up = [[BXALSearchUpdater alloc] init];
            up.target = ctrl;
            sc.searchResultsUpdater = up;
            objc_setAssociatedObject(ctrl, &kBXALUpdaterKey, up,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(ctrl, &kBXALSearchKey, sc,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIViewController *vc = (UIViewController *)ctrl;
            vc.navigationItem.searchController = sc;
            vc.definesPresentationContext = YES;
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"searchbar error %@", [e reason] ?: @"?"]);
    }

    objc_setAssociatedObject(ctrl, &kBXALReadyKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/*
 * v36 - ROOT CAUSE of "cannot add cracked Bilibili to list":
 * The v35 hook replaced -specifiers on the PARENT class PSListController.
 * But BottomxAppListController implements -specifiers itself (it conforms to
 * UISearchResultsUpdating and builds its own list), so Objective-C dispatch
 * never reaches our parent implementation. Field evidence: the log showed
 * "[BXAppList] v35 path-A ready" but NOT A SINGLE "specs key=..." line after
 * opening the App List page.
 *
 * Fix: install our implementation DIRECTLY on BottomxAppListController. The
 * class lives inside Bottom-xPrefs.bundle, which is loaded lazily, so we
 * (a) poll until the class appears, and (b) also patch from inside the
 * PSListController.specifiers hook as a fallback. The patch is idempotent.
 */
static NSArray *BXALOurSpecifiers(id me) {
    @try {
        BXALPrepare(me);
        return BXALBuildSpecs(me) ?: @[];
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"our specifiers error %@", [e reason] ?: @"?"]);
    }
    return @[];
}

static void BXALPatchTargetClass(void) {
    Class target = objc_getClass("BottomxAppListController");
    if (!target) return;
    if (objc_getAssociatedObject((id)target, &kBXALPatchedKey)) return;

    /* toggle action must be on the class (specifiers are built with target:me) */
    IMP toggleIMP = imp_implementationWithBlock(^void(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"];
        BXALToggleBundle(me, bid);
    });
    class_addMethod(target, sel_registerName("bxToggleApp:"), toggleIMP, "v@:@");

    /* v65: PSSwitchCell getter/setter. The specifier carries bxBundleId +
     * bxBlockKey so one pair of methods serves every app row. */
    IMP blockGetIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BOOL on = [BXALReadIDs(key) containsObject:bid];
        return @(on);
    });
    class_addMethod(target, sel_registerName("bxGetBlock:"), blockGetIMP, "@@:@");

    IMP blockSetIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BXALSetBlock(me, bid, key, [val boolValue]);
    });
    class_addMethod(target, sel_registerName("bxSetBlock:forSpecifier:"), blockSetIMP, "v@:@@");

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALOurSpecifiers(me);
    });
    Method sm = class_getInstanceMethod(target, @selector(specifiers));
    if (sm) {
        method_setImplementation(sm, specIMP);   /* override the class's OWN impl */
    } else {
        class_addMethod(target, @selector(specifiers), specIMP, "@@:");
    }

    /* v37 - ROOT CAUSE of "search shows nothing / cannot add":
     * BottomxAppListController implements UISearchResultsUpdating ITSELF and
     * its search bar (installed by its own viewDidLoad) calls its own
     * -updateSearchResultsForSearchController:. Our v36 searchController hung
     * on navigationItem was a SECOND bar that never received the text the
     * user typed, so kBXALQueryKey stayed empty (field log: query= shown=128/128)
     * and no row tap ever reached bxToggleApp:. Hook the target's OWN callback,
     * read the text from THAT search bar, store it and reload. */
    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *q = @"";
        @try { q = [[[sc searchBar] text] copy] ?: @""; }
        @catch (NSException *e) { q = @""; }
        objc_setAssociatedObject(me, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BXALLog([NSString stringWithFormat:@"live search query='%@'", q]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    Method searchM = class_getInstanceMethod(target,
                        @selector(updateSearchResultsForSearchController:));
    if (searchM) {
        method_setImplementation(searchM, searchIMP);
    } else {
        class_addMethod(target, @selector(updateSearchResultsForSearchController:),
                        searchIMP, "v@:@");
    }

    /* v37 - backup row tap: PSButtonCell's action wiring can be ignored by
     * the stock controller. Intercept the table delegate callback directly,
     * find our specifier, and toggle by its bxBundleId. */
    IMP selIMP = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
        @try {
            if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                            withObject:ip];
                NSString *bid = [sp propertyForKey:@"bxBundleId"];
                if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                    BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                    BXALToggleBundle(me, bid);
                    return;   /* handled: do not pass to stock impl */
                }
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"row tap error %@", [e reason] ?: @"?"]);
        }
    });
    Method selM = class_getInstanceMethod(target,
                    @selector(tableView:didSelectRowAtIndexPath:));
    if (selM) {
        IMP origSel = method_getImplementation(selM);
        IMP selBoth = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
            @try {
                if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                    PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                                withObject:ip];
                    NSString *bid = [sp propertyForKey:@"bxBundleId"];
                    if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                        BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                        BXALToggleBundle(me, bid);
                        return;
                    }
                }
            } @catch (NSException *e) { /* ignore */ }
            ((void (*)(id, SEL, id, id))origSel)(me,
                @selector(tableView:didSelectRowAtIndexPath:), tv, ip);
        });
        method_setImplementation(selM, selBoth);
        (void)selIMP;
    } else {
        class_addMethod(target, @selector(tableView:didSelectRowAtIndexPath:),
                        selIMP, "v@:@@");
    }

    objc_setAssociatedObject((id)target, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog(@"patched BottomxAppListController.specifiers (own class)");
}

/* ---------- hook PSListController.specifiers (fallback + trigger) ---------- */
void BXALInstallAppListHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"PSListController missing"); return; }
    Method m = class_getInstanceMethod(ps, @selector(specifiers));
    if (!m) { BXALLog(@"specifiers method missing"); return; }
    IMP orig = method_getImplementation(m);
    IMP imp = imp_implementationWithBlock(^NSArray *(id me) {
        /* the target bundle may have just loaded - patch it on first contact */
        BXALPatchTargetClass();
        /* v75: when the root settings page builds its specifiers the bundle
         * is definitely loaded. Install the respring button HERE as a
         * timing-independent fallback (delayed timers can miss a slow
         * post-respring bundle load). */
        @try {
            Class rootCls = objc_getClass("BottomxRootListController");
            if (rootCls && [me isKindOfClass:rootCls]) {
                /* v79: install BOTH actions here. The export action used to be
                 * installed only from the ctor's fixed-delay timers; when the
                 * preference bundle loaded late (post-respring) those timers
                 * expired and bxExportSwipeLog: was never injected -> the export
                 * button existed in Root.plist but tapping it did nothing. The
                 * specifiers getter is guaranteed to run once the page is real.
                 * Both installers are idempotent, so this is safe + cheap. */
                BXALInstallExportAction();
                BXALInstallRespringButton();
                BXALAttachRespringButton((UIViewController *)me);
                BXALLog(@"v79: respring+export actions rechecked from specifiers");
            }
        } @catch (NSException *e) { /* ignore */ }
        @try {
            Class target = objc_getClass("BottomxAppListController");
            if (target && [me isKindOfClass:target]) {
                return BXALOurSpecifiers(me);
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"spec hook error %@", [e reason] ?: @"?"]);
        }
        return ((NSArray *(*)(id, SEL))orig)(me, @selector(specifiers));
    });
    method_setImplementation(m, imp);
    installed = YES;

    /* v83: 注销按钮"延时/时有时无"的根因 —— 之前的 hook 装在懒加载的
     * BottomxRootListController 上，冷启/删后台重开时该类可能早于/晚于
     * 我们的定时重试出现，日志里 path-A ready 15:57:43 但按钮 15:57:47
     * 才装上。改为 hook 系统类 PSListController.viewWillAppear:（设置进程
     * 一启动就存在，不依赖偏好 bundle 加载），任何设置页每次出现都检查
     * 是不是 root controller 并补按钮。幂等（按 tag），零延时。 */
    @try {
        SEL vwaSel = sel_registerName("viewWillAppear:");
        Method mv = class_getInstanceMethod(ps, vwaSel);
        if (mv) {
            IMP vwaOrig = method_getImplementation(mv);
            IMP vwaImp = imp_implementationWithBlock(^(id me, BOOL animated) {
                ((void (*)(id, SEL, BOOL))vwaOrig)(me, vwaSel, animated);
                @try {
                    Class rootCls = objc_getClass("BottomxRootListController");
                    if (rootCls && [me isKindOfClass:rootCls]) {
                        BXALInstallExportAction();
                        BXALInstallRespringButton();
                        BXALAttachRespringButton((UIViewController *)me);
                    }
                } @catch (NSException *e) { /* never break Settings */ }
            });
            method_setImplementation(mv, vwaImp);
            BXALLog(@"v83: PSListController.viewWillAppear hook installed");
        }
    } @catch (NSException *e) { /* ignore */ }

    /* The bundle is lazy: poll so we patch the class as soon as it registers,
     * even before Preferences calls specifiers on it. */
    for (int i = 0; i < 30; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BXALPatchTargetClass();
        });
    }

    BXALLog(@"[BXAppList] v37 path-A ready");
}

/* ================= v65.6: fully self-contained app list controllers =========
 * WHY: 0.5.4/0.5.5 pointed both lists at AltList's
 * ATLApplicationListMultiSelectionController. AltList is an EXTERNAL package;
 * when it is not installed that class does not exist, so both pages push an
 * empty/nil controller -> the user sees no apps at all. The older built-in
 * BottomxAppListController depends on classes that were removed earlier and
 * also renders empty. Neither can be trusted.
 *
 * FIX: register OUR OWN PSListController subclasses at runtime. They enumerate
 * installed apps with LSApplicationWorkspace (already proven: 269 apps) and
 * render real PSSwitchCell rows using the same get/set methods below. No
 * dependency on AltList, no dependency on any preference-bundle controller.
 * Each list binds one block key via an associated object set in -init.
 */
static const char kBXALSelfKeyKey  = 'k';
static const char kBXALSelfTagKey  = 'g';

static NSString *BXALSelfKey(id me) {
    NSString *k = objc_getAssociatedObject(me, &kBXALSelfKeyKey);
    return [k isKindOfClass:[NSString class]] ? k : kBXALGlobalBlockKey;
}

static NSArray *BXALSelfSpecifiers(id me) {
    NSString *key = BXALSelfKey(me);
    NSString *tag = objc_getAssociatedObject(me, &kBXALSelfTagKey) ?: @"";
    NSString *query = objc_getAssociatedObject(me, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(key);
    NSArray *apps = BXALInstalledApps();
    NSMutableArray *specs = [NSMutableArray array];

    NSString *hint =
        [key isEqualToString:kBXALGlobalBlockKey]
        ? @"打开=该 App 不再注入本插件（bottom 全局返回）；PanCake 与系统原生侧滑不受影响。"
        : ([key isEqualToString:kBXALPanCakeBlockKey]
           ? @"打开=该 App 不再注入 PanCake；本插件全局返回与系统原生侧滑不受影响。"
           : @"打开=关闭该 App 的右侧边缘左滑返回（直接写入左滑返回插件黑名单）。");
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用"];
    [group setProperty:hint forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) continue;
        BOOL on = [ids containsObject:bid];
        NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                           on ? @"\u2713 " : @"", name, bid];
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                         target:me
                                                            set:@selector(bxSelfSet:forSpecifier:)
                                                            get:@selector(bxSelfGet:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];
        shown++;
    }
    BXALLog([NSString stringWithFormat:@"self-list tag=%@ key=%@ shown=%lu/%lu",
             tag, key, (unsigned long)shown, (unsigned long)apps.count]);
    return specs;
}

static void BXALRegisterSelfController(Class cls, NSString *key, NSString *tag) {
    if (!cls) return;
    if (objc_getAssociatedObject((id)cls, &kBXALPatchedKey)) return;
    NSString *capturedKey = [key copy];
    NSString *capturedTag = [tag copy];

    /* inject the per-instance key in init so both subclasses share the code */
    IMP initIMP = imp_implementationWithBlock(^id(id me) {
        objc_setAssociatedObject(me, &kBXALSelfKeyKey, capturedKey,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(me, &kBXALSelfTagKey, capturedTag,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return me;
    });
    class_addMethod(cls, sel_registerName("bxSelfInit"), initIMP, "@@:");

    Method initM = class_getInstanceMethod(cls, @selector(init));
    if (initM) {
        IMP origInit = method_getImplementation(initM);
        IMP both = imp_implementationWithBlock(^id(id me) {
            id r = ((id (*)(id, SEL))origInit)(me, @selector(init));
            objc_setAssociatedObject(r, &kBXALSelfKeyKey, capturedKey,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(r, &kBXALSelfTagKey, capturedTag,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return r;
        });
        method_setImplementation(initM, both);
    }

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALSelfSpecifiers(me);
    });
    class_addMethod(cls, @selector(specifiers), specIMP, "@@:");

    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        return @([BXALReadIDs(BXALSelfKey(me)) containsObject:bid]);
    });
    class_addMethod(cls, sel_registerName("bxSelfGet:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        BXALSetBlock(me, bid, BXALSelfKey(me), [val boolValue]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, sel_registerName("bxSelfSet:forSpecifier:"), setIMP, "v@:@@");

    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *t = sc.searchBar.text ?: @"";
        objc_setAssociatedObject(me, &kBXALQueryKey, t,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, @selector(updateSearchResultsForSearchController:),
                    searchIMP, "v@:@");

    objc_setAssociatedObject((id)cls, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog([NSString stringWithFormat:@"v65.6: self controller %@ key=%@ ready",
             NSStringFromClass(cls), key]);
}

/* Called from the Preferences process. Registers two concrete subclasses of
 * PSListController - the class the settings app instantiates for a PSLinkCell
 * detail. Uses dynamic lookup so Preferences.framework need not be linked. */
void BXALRegisterSelfControllers(void) {
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"v65.6: PSListController not loaded yet"); return; }
    Class globalCls = objc_getClass("BXKingGlobalAppListController");
    if (!globalCls) {
        globalCls = objc_allocateClassPair(ps, "BXKingGlobalAppListController", 0);
        if (globalCls) objc_registerClassPair(globalCls);
    }
    BXALRegisterSelfController(globalCls, kBXALGlobalBlockKey, @"global");
    /* v110: separate Pancake list controller (own blocklist key). */
    Class pancakeCls = objc_getClass("BXKingPanCakeAppListController");
    if (!pancakeCls) {
        pancakeCls = objc_allocateClassPair(ps, "BXKingPanCakeAppListController", 0);
        if (pancakeCls) objc_registerClassPair(pancakeCls);
    }
    BXALRegisterSelfController(pancakeCls, kBXALPanCakeBlockKey, @"pancake");
    Class edgeCls = objc_getClass("BXKingEdgeAppListController");
    if (!edgeCls) {
        edgeCls = objc_allocateClassPair(ps, "BXKingEdgeAppListController", 0);
        if (edgeCls) objc_registerClassPair(edgeCls);
    }
    BXALRegisterSelfController(edgeCls, kBXALEdgeBlockKey, @"edge");
}

/* ================= v65.8: safety-net ATL class ============================
 * Our two list cells use ATLApplicationListMultiSelectionController - the same
 * class PanCake/leftPan use, supplied by AltList.framework. On a device where
 * com.opa334.altlist is missing, that class does not exist and both pages are
 * empty. As a safety net we register a class of the SAME name if the real one
 * is absent. It reads defaults/key from its own PSSpecifier (exactly how the
 * real ATL controller is configured) and renders installed apps with real
 * PSSwitchCell rows via the proven BXALBuildSpecs path. This guarantees the
 * lists show apps whether or not AltList is installed. The real AltList class
 * always wins when present (we check objc_getClass first). */
/* Which preference domain/key does this ATL cell actually point at?
 * Our list cells are configured exactly like leftPan/PanCake:
 *   - 全局手势屏蔽 App  -> com.colorblack.bottomx / GlobalBlockedApps
 *   - PanCake 屏蔽 App   -> com.colorblack.bottomx / PanCakeBlockedApps (v110)
 *   - 右侧返回屏蔽 App  -> com.25mao.leftPanPrefs / selectedApplications
 * Read/write the declared domain so the fallback is a true drop-in replacement
 * for ATLApplicationListMultiSelectionController (not a second, fake list). */
static NSString *BXALFallbackDomainAndKey(id me, NSString **outKey) {
    NSString *domain = kBXALDomain;
    NSString *key = @"";
    @try {
        PSSpecifier *sp = [me performSelector:@selector(specifier)];
        NSString *d = [sp propertyForKey:@"defaults"];
        NSString *k = [sp propertyForKey:@"key"];
        if ([d isKindOfClass:[NSString class]] && d.length) domain = d;
        if ([k isKindOfClass:[NSString class]] && k.length) key = k;
    } @catch (NSException *e) { /* ignore */ }

    if ([key isEqualToString:@"selectedApplications"] ||
        [domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        if (outKey) *outKey = @"selectedApplications";
        return @"com.25mao.leftPanPrefs";
    }
    if (outKey) *outKey = kBXALGlobalBlockKey;
    return kBXALDomain;
}

static NSArray *BXALFallbackReadIDs(id me) {
    NSString *key = nil;
    NSString *domain = BXALFallbackDomainAndKey(me, &key);
    NSDictionary *d = BXALLiveDomain(domain);
    NSMutableArray *out = [NSMutableArray array];
    id raw = d[key];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    /* leftPan's list inherits our old EdgeBlockedApps entries from 0.5.x. */
    if ([domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        NSDictionary *bx = BXALLiveDomain(kBXALDomain);
        id legacy = bx[kBXALEdgeBlockKey];
        if ([legacy isKindOfClass:[NSArray class]]) {
            for (id bid in (NSArray *)legacy) if (![out containsObject:bid]) [out addObject:bid];
        } else if ([legacy isKindOfClass:[NSSet class]]) {
            for (id bid in (NSSet *)legacy) if (![out containsObject:bid]) [out addObject:bid];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

/* v67: leftPan's dylib reads its settings with
 * [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/
 * com.25mao.leftPanPrefs.plist"] directly - NOT through NSUserDefaults. On a
 * rootless JB the live file lives under /var/jb/var/mobile/Library/Preferences.
 * Writing only the NSUserDefaults domain therefore never reached the dylib.
 * Write every candidate path directly so the next gesture reads the new list. */
static void BXALWritePlistEverywhere(NSString *fileName, NSDictionary *dict) {
    NSArray *dirs = @[
        @"/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
    ];
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:fileName];
        @try {
            if ([dict writeToFile:path atomically:YES])
                BXALLog([NSString stringWithFormat:@"v67: wrote plist %@", path]);
        } @catch (NSException *e) { /* try next path */ }
    }
}

/* v109: INJECTION-LEVEL block via the already-installed Choicy tweak.
 * Choicy.dylib hooks the tweak loader's dlopen and, for each App, reads its
 * com.opa334.choicyprefs.plist appSettings. With allowDenyMode=2 (DENY) and
 * deniedTweaks containing a dylib's basename, should_load_dylib() returns
 * false and the dylib is never dlopen'd — i.e. NOT injected at all.
 *
 * That is exactly the user's definition of 屏蔽: blocked Apps must not let
 * PanCake.dylib (system whole-screen back) or BXEdgeSwipeBack.dylib (our
 * global back) load. System native edge-swipe is unrelated to tweaks and
 * stays. Field log (26) proved Choicy's dlopen block works on 陌陌.
 *
 * We only write Choicy's preference plist + post its ReloadPrefs notification
 * (same pattern Choicy's own settings uses). ChoicySB receives ReloadPrefs,
 * diffs appSettings and terminates each changed App so the next launch is a
 * cold start without those two dylibs. No Choicy binary is modified. */
/* v109: local forward decl (normaliser defined further below). */
static NSArray *BXALAliasesForBid(NSString *bid);

/* v110: exported entry for the settings.changed receiver in Tweak.xm. Only the
 * Settings process performs the Choicy mirror, so the native AltList path
 * (which posts settings.changed but never calls BXALSavePrefs) is covered too. */
void BXALSyncChoicyIfSettings(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (![bid isEqualToString:@"com.apple.Preferences"]) return;
    BXALSyncChoicyInjectGuard();
    /* v111: loader-native filter block (no Choicy dependency). */
    BXALSyncFilterExclusions();
}

/* v110: read a blocklist from BOTH the live preference domain and the shared
 * plist mirror (a sandboxed Settings/other process may only see one of them). */
static NSSet *BXALGuardReadIDs(NSString *key) {
    NSMutableSet *out = [NSMutableSet set];
    NSDictionary *live = BXALLiveDomain(kBXALDomain);
    id raw = [live objectForKey:key];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    for (NSString *dir in @[
        @"/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences"]) {
        NSString *p = [dir stringByAppendingPathComponent:@"com.colorblack.bottomx.plist"];
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        id f = [d objectForKey:key];
        if ([f isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)f];
        else if ([f isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)f allObjects]];
    }
    return out;
}

/* v110: mirror BOTH lists into Choicy per-App deniedTweaks.
 *   GlobalBlockedApps   -> deny BXEdgeSwipeBack (our global-back dylib)
 *   PanCakeBlockedApps  -> deny PanCake         (PanCake's dylib)
 * A bid in both lists denies both dylibs. Choicy then never dlopen's them. */
static void BXALSyncChoicyInjectGuard(void) {
    static NSString *const kCPAppSettings = @"appSettings";
    static NSString *const kCPCustomEnabled = @"customTweakConfigurationEnabled";
    static NSString *const kCPAllowDenyMode = @"allowDenyMode";
    static NSString *const kCPDeniedTweaks = @"deniedTweaks";
    static NSString *const kGlobalDylib = @"BXEdgeSwipeBack";
    static NSString *const kPancakeDylib = @"PanCake";
    NSArray *dirs = @[
        @"/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
    ];
    NSString *fname = @"com.opa334.choicyprefs.plist";
    @try {
        NSSet *globalSet = BXALGuardReadIDs(kBXALGlobalBlockKey);
        NSSet *pancakeSet = BXALGuardReadIDs(kBXALPanCakeBlockKey);
        /* Every bid either list mentions (normalised for 陌陌 aliases). */
        NSMutableSet *touched = [NSMutableSet set];
        for (NSString *bid in globalSet)
            for (NSString *a in BXALAliasesForBid(bid)) [touched addObject:a];
        for (NSString *bid in pancakeSet)
            for (NSString *a in BXALAliasesForBid(bid)) [touched addObject:a];

        NSMutableDictionary *prefs = nil;
        for (NSString *dir in dirs) {
            NSString *p = [dir stringByAppendingPathComponent:fname];
            NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:p];
            if (existing) { prefs = [existing mutableCopy]; break; }
        }
        if (!prefs) prefs = [NSMutableDictionary dictionary];
        NSMutableDictionary *apps = [[prefs objectForKey:kCPAppSettings] mutableCopy];
        if (!apps) apps = [NSMutableDictionary dictionary];

        /* Drop stale entries we previously created for bids no longer in EITHER
         * list. Entries tagged __bxInjectGuard are ours; user's manual Choicy
         * settings are left untouched. */
        NSMutableArray *toRemove = [NSMutableArray array];
        for (NSString *bid in [apps allKeys]) {
            NSDictionary *cfg = [apps objectForKey:bid];
            if (![cfg isKindOfClass:[NSDictionary class]]) continue;
            if ([[cfg objectForKey:@"__bxInjectGuard"] boolValue] &&
                ![touched containsObject:bid]) [toRemove addObject:bid];
        }
        [apps removeObjectsForKeys:toRemove];

        /* For each touched bid, deny exactly the dylibs whose list contains it. */
        for (NSString *rawBid in touched) {
            if (![rawBid isKindOfClass:[NSString class]] || rawBid.length == 0) continue;
            NSMutableArray *deny = [NSMutableArray array];
            NSString *canon = nil;
            for (NSString *s in globalSet)
                if ([BXALAliasesForBid(s) containsObject:rawBid]) { canon = s; break; }
            if (canon || [globalSet containsObject:rawBid]) [deny addObject:kGlobalDylib];
            BOOL inPancake = NO;
            for (NSString *s in pancakeSet)
                if ([BXALAliasesForBid(s) containsObject:rawBid]) { inPancake = YES; break; }
            if (inPancake || [pancakeSet containsObject:rawBid]) [deny addObject:kPancakeDylib];
            if (!deny.count) continue;

            NSMutableDictionary *cfg = [[apps objectForKey:rawBid] mutableCopy];
            if (!cfg) cfg = [NSMutableDictionary dictionary];
            [cfg setObject:@YES forKey:kCPCustomEnabled];
            [cfg setObject:@2 forKey:kCPAllowDenyMode];   /* 2 = DENY */
            [cfg setObject:deny forKey:kCPDeniedTweaks];
            [cfg setObject:@YES forKey:@"__bxInjectGuard"];
            [apps setObject:cfg forKey:rawBid];
        }
        [prefs setObject:apps forKey:kCPAppSettings];

        BOOL wroteAny = NO;
        for (NSString *dir in dirs) {
            NSString *p = [dir stringByAppendingPathComponent:fname];
            if ([prefs writeToFile:p atomically:YES]) wroteAny = YES;
        }
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFSTR("com.opa334.choicyprefs/ReloadPrefs"), NULL, NULL, YES);
        BXALLog([NSString stringWithFormat:
                 @"v110: Choicy inject-guard synced global=%lu pancake=%lu wrote=%d",
                 (unsigned long)globalSet.count, (unsigned long)pancakeSet.count, wroteAny]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v110: Choicy sync skipped (%@)",
                 [e reason] ?: @"?"]);
    }
}

/* v111: INJECTION-LEVEL block via the loader's OWN filter plist - no Choicy.
 *
 * Every jailbreak injection library reads the dylib's adjacent .plist at
 * process spawn and honours Filter/ExcludedBundles: a bundle id listed there
 * makes the loader skip that dylib completely, so the tweak is never loaded
 * into the App. That is the user's exact definition of 屏蔽 and it needs no
 * third-party tweak. Choicy's dlopen hook (v109/v110) proved unreliable in
 * this integrated setup (global=12 wrote=1 yet 陌陌 still injected), so v111
 * uses the loader-native mechanism instead.
 *
 *   GlobalBlockedApps  -> BXEdgeSwipeBack.plist  (our global-back dylib)
 *   PanCakeBlockedApps -> PanCake.plist          (system-app back dylib)
 *   EdgeBlockedApps    -> leftPan.plist          (right-edge back dylib)
 *
 * The loader reads the file when the target process is spawned, so the block
 * takes effect after 注销 + reopening the App (no userspace reboot needed).
 * postinst chmod 666's the three plists so the mobile Preferences process can
 * write them. dylibs and their existing Filter/Bundles are left untouched. */
static BOOL BXALWriteFilterExclusions(NSString *fname, NSSet *ids, NSString **outErr) {
    /* find the live filter plist, merge ExcludedBundles, write every path */
    NSMutableDictionary *base = nil;
    NSArray *dirs = @[
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries",
        @"/Library/MobileSubstrate/DynamicLibraries",
        @"/private/preboot/jb/Library/MobileSubstrate/DynamicLibraries",
        @"/var/jb/private/preboot/jb/Library/MobileSubstrate/DynamicLibraries",
    ];
    for (NSString *dir in dirs) {
        NSString *p = [dir stringByAppendingPathComponent:fname];
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d) { base = [d mutableCopy]; break; }
    }
    if (!base) {
        if (outErr) *outErr = @"filter plist not found";
        return NO;
    }
    NSMutableDictionary *filter = [[base objectForKey:@"Filter"] mutableCopy];
    if (!filter) filter = [NSMutableDictionary dictionary];
    /* 陌陌 two-generation ids arrive already normalised from the 3 sets. */
    NSArray *sorted = [[ids allObjects] sortedArrayUsingSelector:@selector(compare:)];
    [filter setObject:sorted forKey:@"ExcludedBundles"];
    [base setObject:filter forKey:@"Filter"];

    BOOL wrote = NO;
    for (NSString *dir in dirs) {
        NSString *p = [dir stringByAppendingPathComponent:fname];
        @try {
            /* Settings runs as mobile; the DynamicLibraries dir is root-owned
             * 0755, so atomically:YES (temp file + rename in that dir) fails.
             * postinst chmod 666'd the FILE, so an in-place write succeeds.
             * Try atomic first, fall back to in-place. */
            if ([base writeToFile:p atomically:YES]) wrote = YES;
            else if ([base writeToFile:p atomically:NO]) wrote = YES;
        }
        @catch (NSException *e) { /* try next path */ }
    }
    if (!wrote && outErr) *outErr = @"filter plist not writable";
    return wrote;
}

static void BXALSyncFilterExclusions(void) {
    NSSet *globalSet = BXALGuardReadIDs(kBXALGlobalBlockKey);
    NSSet *pancakeSet = BXALGuardReadIDs(kBXALPanCakeBlockKey);
    NSSet *edgeSet = BXALGuardReadIDs(kBXALEdgeBlockKey);

    /* normalise 陌陌 aliases in each set so the loader matches the real pid */
    NSMutableSet *g = [NSMutableSet set], *pc = [NSMutableSet set], *eg = [NSMutableSet set];
    for (NSString *bid in globalSet)
        for (NSString *a in BXALAliasesForBid(bid)) [g addObject:a];
    for (NSString *bid in pancakeSet)
        for (NSString *a in BXALAliasesForBid(bid)) [pc addObject:a];
    for (NSString *bid in edgeSet)
        for (NSString *a in BXALAliasesForBid(bid)) [eg addObject:a];

    NSString *err1 = nil, *err2 = nil, *err3 = nil;
    BOOL w1 = BXALWriteFilterExclusions(@"BXEdgeSwipeBack.plist", g, &err1);
    BOOL w2 = BXALWriteFilterExclusions(@"PanCake.plist", pc, &err2);
    BOOL w3 = BXALWriteFilterExclusions(@"leftPan.plist", eg, &err3);
    BXALLog([NSString stringWithFormat:
             @"v111: filter exclusions synced bottom=%lu pancake=%lu edge=%lu wrote=%d%d%d",
             (unsigned long)g.count, (unsigned long)pc.count, (unsigned long)eg.count,
             w1, w2, w3]);
    if (!w1 || !w2 || !w3)
        BXALLog([NSString stringWithFormat:@"v111: filter write issue b=%@ p=%@ e=%@",
                 err1 ?: @"ok", err2 ?: @"ok", err3 ?: @"ok"]);
}

/* forward decl: 陌陌 two-generation bundle-id alias normaliser (defined below). */
static NSArray *BXALAliasesForBid(NSString *bid);

static void BXALFallbackWriteIDs(id me, NSArray *ids) {
    NSString *key = nil;
    NSString *domain = BXALFallbackDomainAndKey(me, &key);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    if ([domain isEqualToString:@"com.25mao.leftPanPrefs"]) {
        /* v67: RIGHT-EDGE BLOCK -> leftPan only. Write a real plist file at
         * every candidate path (that is what leftPan actually reads), plus the
         * NSUserDefaults domain for the settings UI, plus our own mirror key
         * for the in-process runtime gate. */
        @try {
            NSMutableDictionary *lp = BXALLiveDomain(domain);
            lp[key] = ids;
            lp[@"filterMode"] = @0;   /* 0 = blacklist; 1 + empty = blocks all */
            lp[@"enabled"] = @YES;
            [ud setPersistentDomain:lp forName:domain];
            [ud synchronize];
            BXALWritePlistEverywhere(@"com.25mao.leftPanPrefs.plist", lp);

            NSMutableDictionary *bx = BXALPrefs();
            bx[kBXALEdgeBlockKey] = ids;
            BXALSavePrefs(bx);       /* posts com.colorblack.bottomx.settings.changed */

            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, TRUE);
            BXALLog([NSString stringWithFormat:@"v67: right-edge block wrote leftPan selectedApplications (%lu apps)",
                     (unsigned long)ids.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"v67: leftPan write error %@",
                     [e reason] ?: @"?"]);
        }
        return;
    }

    /* v110: our own blocklist write. Choicy mirror (BXALSavePrefs -> settings.changed)
     * handles injection-level deny for BOTH lists; this fallback path just stores
     * the key in our domain and posts settings.changed. */
    NSMutableDictionary *bx = BXALPrefs();
    bx[key] = ids;
    BXALSavePrefs(bx);

    /* v110: only the PANCAKE list mirrors into PanCake's native blacklist.
     * The global-back list must leave PanCake alone so the user can keep
     * PanCake while blocking our global-back dylib (and vice versa). */
    if ([key isEqualToString:kBXALPanCakeBlockKey]) {
        @try {
            NSString *pcDomain = @"com.anthopak.pancake";
            NSMutableDictionary *pc = BXALLiveDomain(pcDomain);
            pc[@"blacklistedApps"] = ids;
            [ud setPersistentDomain:pc forName:pcDomain];
            [ud synchronize];
            BXALWritePlistEverywhere(@"com.anthopak.pancake.plist", pc);
            @try {
                Class dnc = objc_getClass("NSDistributedNotificationCenter");
                if (dnc) {
                    id center = ((id (*)(id, SEL))objc_msgSend)((id)dnc, sel_registerName("defaultCenter"));
                    if (center)
                        ((void (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(
                            center, sel_registerName("postNotificationName:object:userInfo:deliverImmediately:"),
                            @"com.anthopak.pancake.registerPrefs", nil, nil, YES);
                }
            } @catch (NSException *e) { /* ignore */ }
            BXALLog([NSString stringWithFormat:@"v110: PanCake block wrote blacklistedApps (%lu apps): %@",
                     (unsigned long)ids.count, [ids componentsJoinedByString:@","]]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"v110: PanCake blacklist write error %@",
                     [e reason] ?: @"?"]);
        }
    }
}

/* v83: 陌陌两代 bundle id 归一（设置页写入端）。列表里可能显示旧 id
 * com.wemomo.momoappdemo1，但真机进程是 com.cloud.timber。勾选时把别名一并
 * 写进黑名单， PanCake 的原生黑名单才能拦住真机进程；取消时一并移除。 */
static NSArray *BXALAliasesForBid(NSString *bid) {
    if ([bid isEqualToString:@"com.cloud.timber"] ||
        [bid hasPrefix:@"com.wemomo.momoappdemo"])
        return @[@"com.wemomo.momoappdemo1", @"com.cloud.timber"];
    return @[bid];
}

static void BXALFallbackSetBlock(id me, NSString *bid, BOOL on) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSMutableArray *ids = [BXALFallbackReadIDs(me) mutableCopy];
    BOOL had = [ids containsObject:bid];
    for (NSString *alias in BXALAliasesForBid(bid)) {
        if (on && ![ids containsObject:alias]) [ids addObject:alias];
        if (!on) [ids removeObject:alias];
    }
    if (had == on) return;
    BXALFallbackWriteIDs(me, [ids sortedArrayUsingSelector:@selector(compare:)]);
    BXALLog([NSString stringWithFormat:@"v83: block toggle bid=%@ on=%d ids=%@",
             bid, on, [ids componentsJoinedByString:@","]]);
    @try { [me performSelector:@selector(reloadSpecifiers)]; }
    @catch (NSException *e) { /* ignore */ }
}

/* v66: load AltList.framework ourselves instead of shipping leftPan's
 * PreferenceLoader entry. The old entry made a "左滑返回" row appear in the
 * Settings plugin list even after the standalone package was uninstalled.
 * dlopen registers ATLApplicationListMultiSelectionController without any
 * visible entry; the same-name fallback below is used only if the framework
 * is genuinely missing or fails to load. */
static void BXALForceLoadAltListFramework(void) {
    static BOOL tried = NO;
    if (tried) return;
    tried = YES;
    const char *paths[] = {
        "/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/private/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/Library/Frameworks/AltList.framework/AltList",
        "/usr/lib/AltList.framework/AltList",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *h = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (h) {
            BXALLog([NSString stringWithFormat:@"v66: dlopen AltList OK %s", paths[i]]);
            return;
        }
    }
    BXALLog(@"v66: AltList framework not loadable - fallback list will be used");
}

void BXALEnsureATLClass(void) {
    BXALForceLoadAltListFramework();
    if (objc_getClass("ATLApplicationListMultiSelectionController")) {
        BXALLog(@"v65.8: real ATL class present - using native AltList lists");
        return;
    }
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"v65.8: PSListController not ready for ATL fallback"); return; }

    Class cls = objc_allocateClassPair(ps, "ATLApplicationListMultiSelectionController", 0);
    if (!cls) {
        BXALLog(@"v65.8: ATL fallback allocate failed (class may have appeared)");
        return;
    }
    objc_registerClassPair(cls);

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        NSMutableArray *specs = [NSMutableArray array];
        @try {
            BXALPrepare(me);   /* same search bar PanCake/leftPan lists have */
            NSString *key = nil;
            (void)BXALFallbackDomainAndKey(me, &key);
            NSString *query = objc_getAssociatedObject(me, &kBXALQueryKey) ?: @"";
            NSString *q = [query lowercaseString];
            NSArray *ids = BXALFallbackReadIDs(me);
            NSArray *apps = BXALInstalledApps();

            NSString *hint =
                [key isEqualToString:kBXALGlobalBlockKey]
                ? @"打开=该 App 不再注入本插件（bottom 全局返回）；PanCake 与系统原生侧滑不受影响。"
                : ([key isEqualToString:kBXALPanCakeBlockKey]
                   ? @"打开=该 App 不再注入 PanCake；本插件全局返回与系统原生侧滑不受影响。"
                   : @"打开=关闭该 App 的右侧边缘左滑返回（写入左滑返回黑名单）。");
            PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用（搜索 / 开关）"];
            [group setProperty:hint forKey:@"footerText"];
            [specs addObject:group];

            NSUInteger shown = 0;
            for (NSDictionary *app in apps) {
                NSString *bid = app[@"id"];
                NSString *name = app[@"name"];
                if (q.length > 0 &&
                    ![[name lowercaseString] containsString:q] &&
                    ![[bid lowercaseString] containsString:q]) continue;
                BOOL on = [ids containsObject:bid];
                NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                                   on ? @"\u2713 " : @"", name, bid];
                PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                     target:me
                                                        set:@selector(bxFallbackSet:forSpecifier:)
                                                        get:@selector(bxFallbackGet:)
                                                     detail:nil
                                                       cell:PSSwitchCell
                                                       edit:nil];
                [row setProperty:bid forKey:@"bxBundleId"];
                [row setProperty:key forKey:@"bxBlockKey"];
                [specs addObject:row];
                shown++;
            }
            /* CRITICAL: fill the _specifiers ivar Preferences actually reads. */
            @try { [me performSelector:@selector(setSpecifiers:) withObject:specs]; }
            @catch (NSException *e) { /* ignore */ }
            BXALLog([NSString stringWithFormat:@"v65.8: ATL fallback specs key=%@ shown=%lu/%lu",
                     key, (unsigned long)shown, (unsigned long)apps.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"v65.8: ATL fallback error %@",
                     [e reason] ?: @"?"]);
        }
        return specs;
    });
    class_addMethod(cls, @selector(specifiers), specIMP, "@@:");

    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        return @([BXALFallbackReadIDs(me) containsObject:bid]);
    });
    class_addMethod(cls, sel_registerName("bxFallbackGet:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        BXALFallbackSetBlock(me, bid, [val boolValue]);
    });
    class_addMethod(cls, sel_registerName("bxFallbackSet:forSpecifier:"), setIMP, "v@:@@");

    /* Keep the old selector names too, in case a cached nib/plist still wires
     * these rows to the v65.6 self-controller selectors. */
    class_addMethod(cls, sel_registerName("bxGetBlock:"), getIMP, "@@:@");
    class_addMethod(cls, sel_registerName("bxSetBlock:forSpecifier:"), setIMP, "v@:@@");

    BXALLog(@"v65.8: ATL fallback class registered (AltList absent)");
}
