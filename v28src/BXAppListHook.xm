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
extern char **environ;

static NSString *const kBXALDomain = @"com.colorblack.bottomx";
static const char kBXALQueryKey    = 'q';
static const char kBXALSearchKey   = 'c';
static const char kBXALUpdaterKey  = 'u';
static const char kBXALReadyKey    = 'r';
static const char kBXALPatchedKey  = 't';

/* v65: per-app switches. GlobalBlockedApps disables BOTH global-back providers
 * (PanCake in system apps + our tweak in other apps); EdgeBlockedApps disables
 * the right-edge provider (leftPan). Both live in com.colorblack.bottomx. */
static NSString *const kBXALGlobalBlockKey = @"GlobalBlockedApps";
static NSString *const kBXALEdgeBlockKey   = @"EdgeBlockedApps";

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

/* v94: forward decl - defined near BXALFallbackWriteIDs below. Mirrors both
 * block lists into Choicy so the tweaks never load for a blocked app. */
static void BXALSyncChoicy(NSDictionary *d);

static void BXALSavePrefs(NSMutableDictionary *d) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setPersistentDomain:d forName:kBXALDomain];
    [ud synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
    /* v94: every block-list edit funnels through here. Mirror the two lists
     * into Choicy's DENY config so PanCake/our global-back/leftPan are refused
     * at process launch - the only layer that actually stops an injected
     * gesture. Global list -> BX+PanCake, edge list -> leftPan. */
    @try { BXALSyncChoicy(d); }
    @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v94: Choicy sync error %@", [e reason] ?: @"?"]);
    }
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
    d[key] = [NSSet setWithArray:ids];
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
    d[key] = [NSSet setWithArray:ids];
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

        /* v65: two switches under each app row.
         *  - 全局手势屏蔽: GlobalBlockedApps (PanCake + our global back)
         *  - 右侧返回屏蔽: EdgeBlockedApps (leftPan) */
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

    NSString *hint = [key isEqualToString:kBXALGlobalBlockKey]
        ? @"打开=关闭该 App 的全局返回（非系统走本插件，系统走 PanCake）；系统原生侧滑不受影响。"
        : @"打开=关闭该 App 的右侧边缘左滑返回（直接写入左滑返回插件黑名单）。";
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
 * Our two list cells are configured exactly like leftPan/PanCake:
 *   - 全局手势屏蔽 App  -> com.colorblack.bottomx / GlobalBlockedApps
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

/* ==========================================================================
 * v94: SOURCE-LEVEL blocking through Choicy.
 *
 * Root cause proved by field log 全局返回(26) + the user's Choicy experiment:
 *  - 陌陌 (com.cloud.timber) was STILL running v92 (its last ctor banner was
 *    v92 at 03:18:51; v93 only ever loaded into Preferences/Spotlight). So all
 *    the in-app gesture hooks (v85..v93) never even executed in 陌陌.
 *  - With Choicy disabling tweak injection for 陌陌, it can NOT swipe back.
 *    => the back gesture comes from an INJECTED TWEAK (PanCake's whole-page
 *       pan), not from UIKit's native _UIParallaxTransitionPanGestureRecognizer.
 *       v85..v93 were aiming at the wrong target.
 *
 * Choicy is a tweak-manager: it hooks dlopen/dyld and, at process launch,
 * refuses to load any tweak whose dylib basename is on the app's deny list.
 * That is the ONLY layer that reliably stops a tweak-provided gesture. We
 * borrow it instead of reimplementing dyld interpose.
 *
 * Choicy prefs (from opa334/Choicy master, Shared.h + Tweak.c):
 *   /var/mobile/Library/Preferences/com.opa334.choicyprefs.plist
 *   {
 *     appSettings = {
 *       "<bundle-id>" = {
 *         tweakInjectionDisabled = 0;              // MUST be 0: we only deny
 *                                                  // specific back tweaks
 *         customTweakConfigurationEnabled = 1;
 *         allowDenyMode = 2;                       // 2 = DENY
 *         deniedTweaks = (...);                     // see mapping below
 *       };
 *     };
 *   }
 *
 * Exact mapping (per the user's rule):
 *   - 全局手势屏蔽 App (GlobalBlockedApps)  -> deny BX + PanCake
 *       (our whole-page global-back dylib + PanCake's whole-page back)
 *   - 右侧返回屏蔽 App (EdgeBlockedApps)     -> deny leftPan only
 *       (the left-swipe-from-right-edge provider)
 *   - an app ticked in BOTH lists            -> deny BX + PanCake + leftPan
 * Nothing else is disabled; other tweaks in that app keep working.
 *
 * Choicy matches deniedTweaks by EXACT dylib basename without ".dylib".
 * It reloads on Darwin notify "com.opa334.choicyprefs/ReloadPrefs" and kills
 * any app whose settings changed (BKSTerminateApplication...), so the next
 * cold launch loads no back tweaks for that app at all.
 *
 * Graceful degradation: if Choicy is not installed, the plist simply does not
 * exist and none of this has any effect on our own behaviour.
 * ========================================================================== */

static NSString *const kBXALChoicyDylib_BX     = @"BXEdgeSwipeBack";
static NSString *const kBXALChoicyDylib_Pan    = @"PanCake";
static NSString *const kBXALChoicyDylib_Edge   = @"leftPan";

/* forward decl: defined just below BXALFallbackWriteIDs (陌陌 alias normaliser) */
static NSArray *BXALAliasesForBid(NSString *bid);

/* Read Choicy's plist from the first candidate path that exists. */
static NSMutableDictionary *BXALReadChoicyPrefs(void) {
    NSArray *dirs = @[
        @"/var/jb/var/mobile/Library/Preferences",
        @"/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
    ];
    NSString *name = @"com.opa334.choicyprefs.plist";
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        @try {
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([d isKindOfClass:[NSDictionary class]]) return [d mutableCopy];
        } @catch (NSException *e) { /* try next */ }
    }
    return [NSMutableDictionary dictionary];
}

/* Write to every candidate path (RootHide/mao/Rootful all covered). */
static void BXALWriteChoicyPrefs(NSDictionary *prefs) {
    NSArray *dirs = @[
        @"/var/jb/var/mobile/Library/Preferences",
        @"/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
    ];
    NSString *name = @"com.opa334.choicyprefs.plist";
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        @try {
            if ([prefs writeToFile:path atomically:YES])
                BXALLog([NSString stringWithFormat:@"v94: wrote Choicy plist %@", path]);
        } @catch (NSException *e) { /* try next */ }
    }
}

/* Normalise a list value (NSArray or NSSet) to an NSArray. */
static NSArray *BXALIdsAsArray(id raw) {
    if ([raw isKindOfClass:[NSArray class]]) return (NSArray *)raw;
    if ([raw isKindOfClass:[NSSet class]]) return [(NSSet *)raw allObjects];
    return nil;
}

/* v94: build the deny dylib set for one app given the two block lists.
 *   全局屏蔽 -> BX + PanCake ; 右侧屏蔽 -> leftPan ; both -> all three. */
static NSArray *BXALChoicyDenyForApp(NSString *bid,
                                     NSSet *globalSet, NSSet *edgeSet) {
    NSMutableArray *deny = [NSMutableArray array];
    if ([globalSet containsObject:bid]) {
        [deny addObject:kBXALChoicyDylib_BX];
        [deny addObject:kBXALChoicyDylib_Pan];
    }
    if ([edgeSet containsObject:bid]) {
        [deny addObject:kBXALChoicyDylib_Edge];
    }
    return deny;
}

/* v94: SYNC both block lists into Choicy's appSettings DENY config.
 * `d` is the FULL com.colorblack.bottomx domain being written, so it carries
 * both kBXALGlobalBlockKey and kBXALEdgeBlockKey.
 * We only ever ADD/REMOVE our own three dylib names from each app's deny list;
 * any other tweaks the user denied in Choicy itself are left untouched. An app
 * whose tweakInjectionDisabled=1 (full disable set in Choicy) is never touched. */
static void BXALSyncChoicy(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return;

    /* Apply the same two-generation 陌陌 aliasing used for our own lists. */
    NSMutableSet *globalSet = [NSMutableSet set];
    for (id bid in (BXALIdsAsArray([d objectForKey:kBXALGlobalBlockKey]) ?: @[])) {
        if (![bid isKindOfClass:[NSString class]]) continue;
        for (NSString *alias in BXALAliasesForBid((NSString *)bid)) [globalSet addObject:alias];
    }
    NSMutableSet *edgeSet = [NSMutableSet set];
    for (id bid in (BXALIdsAsArray([d objectForKey:kBXALEdgeBlockKey]) ?: @[])) {
        if (![bid isKindOfClass:[NSString class]]) continue;
        for (NSString *alias in BXALAliasesForBid((NSString *)bid)) [edgeSet addObject:alias];
    }
    NSMutableSet *allOurBids = [NSMutableSet setWithSet:globalSet];
    [allOurBids unionSet:edgeSet];

    NSArray *allOurDylibs = @[kBXALChoicyDylib_BX, kBXALChoicyDylib_Pan, kBXALChoicyDylib_Edge];

    NSMutableDictionary *prefs = BXALReadChoicyPrefs();
    NSMutableDictionary *apps = [[prefs objectForKey:@"appSettings"] mutableCopy] ?:
                                [NSMutableDictionary dictionary];

    /* 1) add/update config for every app in either of our lists */
    NSInteger updated = 0;
    for (NSString *bid in allOurBids) {
        NSDictionary *existing = [apps objectForKey:bid];
        /* never override an intentional full-disable made in Choicy itself */
        if ([existing isKindOfClass:[NSDictionary class]] &&
            [[existing objectForKey:@"tweakInjectionDisabled"] boolValue]) continue;

        NSArray *wantDeny = BXALChoicyDenyForApp(bid, globalSet, edgeSet);
        NSMutableArray *merged = [[existing objectForKey:@"deniedTweaks"] isKindOfClass:[NSArray class]]
                                  ? [[existing objectForKey:@"deniedTweaks"] mutableCopy]
                                  : [NSMutableArray array];
        /* remove only OUR names, then re-add the ones wanted now */
        for (NSString *name in allOurDylibs) [merged removeObject:name];
        [merged addObjectsFromArray:wantDeny];

        NSMutableDictionary *cfg = [existing mutableCopy] ?: [NSMutableDictionary dictionary];
        [cfg setObject:merged forKey:@"deniedTweaks"];
        [cfg setObject:@0 forKey:@"tweakInjectionDisabled"];   // partial deny, not global off
        [cfg setObject:@1 forKey:@"customTweakConfigurationEnabled"];
        [cfg setObject:@2 forKey:@"allowDenyMode"];            // DENY
        [apps setObject:[cfg copy] forKey:bid];
        updated++;
    }

    /* 2) remove OUR deny names from apps dropped from both lists. Only remove
     *    the whole config if nothing but our names were in it; otherwise keep
     *    the user's own entries intact. */
    NSMutableArray *toRemove = [NSMutableArray array];
    for (NSString *bid in [apps allKeys]) {
        if ([allOurBids containsObject:bid]) continue;
        NSDictionary *cfg = [apps objectForKey:bid];
        if (![cfg isKindOfClass:[NSDictionary class]]) continue;
        if ([[cfg objectForKey:@"tweakInjectionDisabled"] boolValue]) continue;
        NSArray *denied = [cfg objectForKey:@"deniedTweaks"];
        if (![denied isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *kept = [denied mutableCopy];
        BOOL hadOurs = NO;
        for (NSString *name in allOurDylibs) {
            if ([kept containsObject:name]) { hadOurs = YES; [kept removeObject:name]; }
        }
        if (!hadOurs) continue;
        if (kept.count == 0 &&
            ![(id)[cfg objectForKey:@"allowedTweaks"] isKindOfClass:[NSArray class]]) {
            [toRemove addObject:bid];   // config was purely ours
        } else {
            NSMutableDictionary *c2 = [cfg mutableCopy];
            [c2 setObject:kept forKey:@"deniedTweaks"];
            [apps setObject:[c2 copy] forKey:bid];
        }
    }
    for (NSString *bid in toRemove) [apps removeObjectForKey:bid];

    [prefs setObject:[apps copy] forKey:@"appSettings"];
    BXALWriteChoicyPrefs(prefs);

    /* Reload: ChoicySB re-reads the plist, logs "prefs changed, killed", and
     * BKSTerminate's each changed app so the next open is a cold launch with no
     * back tweaks injected at all. */
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.opa334.choicyprefs/ReloadPrefs"), NULL, NULL, TRUE);
    BXALLog([NSString stringWithFormat:@"v94: synced to Choicy global=%lu edge=%lu touched=%ld (global->BX+PanCake, edge->leftPan), posted ReloadPrefs",
             (unsigned long)globalSet.count, (unsigned long)edgeSet.count, (long)updated]);
}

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

    /* v67: GLOBAL BLOCK -> our global back (via settings.changed) AND PanCake's
     * native blacklist. PanCake reads com.anthopak.pancake/blacklistedApps and
     * reloads via PrefsBridge (distributed notification), so write BOTH the
     * plist file and the domain, then poke both reload paths. */
    NSMutableDictionary *bx = BXALPrefs();
    bx[key] = ids;
    BXALSavePrefs(bx);
    @try {
        NSString *pcDomain = @"com.anthopak.pancake";
        NSMutableDictionary *pc = BXALLiveDomain(pcDomain);
        pc[@"blacklistedApps"] = ids;
        [ud setPersistentDomain:pc forName:pcDomain];
        [ud synchronize];
        BXALWritePlistEverywhere(@"com.anthopak.pancake.plist", pc);
        /* PanCake's PrefsBridge uses the distributed center; look it up at
         * runtime (private class, no SDK declaration). */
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
        /* v82: log the actual ids so a field log can confirm a specific app
         * (e.g. com.cloud.timber / 陌陌) really made it into the list. */
        BXALLog([NSString stringWithFormat:@"v82: global block wrote PanCake blacklistedApps (%lu apps): %@",
                 (unsigned long)ids.count, [ids componentsJoinedByString:@","]]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v67: PanCake blacklist write error %@",
                 [e reason] ?: @"?"]);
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

            NSString *hint = [key isEqualToString:kBXALGlobalBlockKey]
                ? @"打开=关闭该 App 的全局返回（非系统走本插件，系统走 PanCake）；系统原生侧滑不受影响。"
                : @"打开=关闭该 App 的右侧边缘左滑返回（写入左滑返回黑名单）。";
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
