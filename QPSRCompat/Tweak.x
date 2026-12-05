// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.9.0 · 基于 applicationState 精确放行）
//
// ===== v0.8.0 诊断的决定性发现（QPSRCompat-13.log）=====
//   每条 URL 的 applicationState 把「冷启动/自动重放」和「用户前台点击」干净分开：
//     进程 72954（杀后台后点目标）:
//       TRACE #1 t=0.080 url=prefs:            state=2   ← 裸 prefs: 系统噪音
//       TRACE #2 t=0.083 url=Prefs:root=Tweaks  state=2   ← 用户目标，但 state=2=Revamp 未就绪 → 进一级页
//     进程 72955（手动开设置后点击）:
//       TRACE #1 t=0.070 url=prefs:            state=2   ← 冷启动裸噪音
//       TRACE #2 t=9.360 url=Prefs:root=Tweaks  state=0   ← 用户点击，前台 → 正常
//     进程 72952（点开面板）:
//       TRACE #1 t=8.295 url=prefs:root=Tweaks%23-85&path=QuickPrefs%23-85 state=2
//       —— 进程已活 8 秒，Revamp 早就绪，虽 state=2 也不该延迟。
//   anim / fromSearch / completion 三者所有 URL 完全相同，无判别价值；调用栈形状不同但太重。
//   => 判别条件 = applicationState + 进程启动后经过时长（elapsed），不是 URL 到达位置。
//
// ===== v0.9.0 逻辑 =====
//   1. 裸 prefs:（无 root/path body）且 elapsed<窗口 → 系统冷启动噪音，丢弃
//      （这就是用户看到的「杀后台第一次跳进设置一级菜单」）。稳定期裸 prefs: 仍放行。
//   2. 冷启动窗口内（elapsed<3s）且 state!=Active 的带 root URL → Revamp 未就绪：
//      延迟到窗口末尾再调原始实现；窗口内若来多条，用递增序号只放最后一条（用户最新意图），
//      前面被取代的直接跳过，避免像 v0.5.0 那样多条同时 fire 互相覆盖。
//   3. 前台（state=Active）或进程已稳定 → 立即原样放行，零延迟。
//   4. %23 失效后缀全量剥离（root + path，继承 v0.5.0）。
//   零干扰基线：不杀进程、不弹窗、不 hook viewDidAppear、不闪退。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / TRACE（含 state） / REWRITE / SKIP_BARE / DELAY hold / DELAY fire /
//         DELAY superseded / PASSTHRU。
// 适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide(隐根) / ElleKit / arm64e / rootless

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <unistd.h>
#include <substrate.h>

#define QP_PREFS_BUNDLE  @"com.apple.Preferences"
#define QP_SB_BUNDLE     @"com.apple.springboard"
#define QP_DEFAULTS      @"com.netskao.qpsrcompat"
#define QP_KEY_ENABLED   @"Enabled"
#define QP_STARTUP_WINDOW 3.0

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static unsigned long QPStartupSeq = 0;   // 冷启动窗口内递增序号：只放最后一条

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

// 裸 prefs:（scheme 后无 body）判定 —— 系统冷启动噪音
static BOOL QPIsBarePrefsURL(NSURL *url) {
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString];
    NSUInteger idx = [scheme length] + 1;  // scheme + ':'
    NSString *body = abs.length > idx ? [abs substringFromIndex:idx] : @"";
    return [body length] == 0;
}

// 把 URL 里所有 %23 及其后的失效后缀整段删掉，直到下一个 & 或结尾。
static NSURL *QPStripHashSuffix(NSURL *url) {
    NSString *abs = [url absoluteString];
    if (!abs) return nil;
    NSMutableString *m = [abs mutableCopy];
    BOOL changed = NO;
    while (true) {
        NSRange r = [m rangeOfString:@"%23"];
        if (r.location == NSNotFound) break;
        NSUInteger end = r.location;
        NSUInteger len = [m length];
        while (end < len && [m characterAtIndex:end] != '&') end++;
        [m deleteCharactersInRange:NSMakeRange(r.location, end - r.location)];
        changed = YES;
    }
    if (!changed || [m length] == 0) return nil;
    return [NSURL URLWithString:m];
}

// ---------------- Hook（MSHookMessageEx：保留原始 IMP 以便延迟调用）----------------
static void QPHookedProcessURL(id self, SEL _cmd, NSURL *url, BOOL animated, BOOL fromSearch, id completion) {
    @autoreleasepool {
        if (!url) {
            if (QPOrigProcessURL) ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, url, animated, fromSearch, completion);
            return;
        }
        CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - QPProcStart;
        UIApplicationState appState = [[UIApplication sharedApplication] applicationState];
        NSString *stateStr = (appState == UIApplicationStateActive) ? @"0" :
                             (appState == UIApplicationStateInactive) ? @"1" : @"2";
        BOOL inStartup = (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW);
        NSURL *use = url;   // 默认原样；块内可能被 %23 剥离替换

        if (QPIsPrefs && QPEnabled()) {
            QPLog([NSString stringWithFormat:@"TRACE t=%.3f state=%@ url=%@ anim=%@ search=%@",
                   elapsed, stateStr, [url absoluteString] ?: @"-",
                   animated ? @"Y" : @"N", fromSearch ? @"Y" : @"N"]);

            // 1. 冷启动窗口内的裸 prefs: → 系统噪音，丢弃（避免落到设置一级菜单）
            if (inStartup && QPIsBarePrefsURL(url)) {
                QPLog([NSString stringWithFormat:@"SKIP_BARE t=%.3f %@", elapsed, [url absoluteString] ?: @"-"]);
                return;
            }

            NSURL *fixed = QPStripHashSuffix(url);
            if (fixed) {
                use = fixed;
                QPLog([NSString stringWithFormat:@"REWRITE %@ -> %@",
                       [url absoluteString] ?: @"-", [use absoluteString] ?: @"-"]);
            }

            // 2. 冷启动窗口 + 非前台 → Revamp 未就绪：延迟放行，只保留最后一条
            if (inStartup && appState != UIApplicationStateActive) {
                unsigned long mySeq = ++QPStartupSeq;
                NSURL *held = [use copy];
                id heldCompletion = [completion copy];
                BOOL heldAnim = animated, heldSearch = fromSearch;
                double wait = QP_STARTUP_WINDOW - elapsed;
                if (wait < 0.25) wait = 0.25;
                QPLog([NSString stringWithFormat:@"DELAY hold seq=%lu t=%.3f %@", mySeq, elapsed, [held absoluteString] ?: @"-"]);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        if (mySeq != QPStartupSeq) {
                            QPLog([NSString stringWithFormat:@"DELAY superseded seq=%lu %@", mySeq, [held absoluteString] ?: @"-"]);
                            return;
                        }
                        QPLog([NSString stringWithFormat:@"DELAY fire seq=%lu %@", mySeq, [held absoluteString] ?: @"-"]);
                        if (QPOrigProcessURL) {
                            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                                self, _cmd, held, heldAnim, heldSearch, heldCompletion);
                        }
                    }
                });
                return;
            }

            // 3. 前台 / 进程稳定 → 立即放行，零延迟
            QPLog([NSString stringWithFormat:@"PASSTHRU t=%.3f state=%@ %@", elapsed, stateStr, [use absoluteString] ?: @"-"]);
        }

        // 走到这里：前台零延迟放行（use 已含 %23 剥离）/ 开关关闭 / 非 Preferences 进程（use==url）
        if (QPOrigProcessURL) {
            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, use, animated, fromSearch, completion);
        }
    }
}

%ctor {
    @autoreleasepool {
        QPProcStart = CFAbsoluteTimeGetCurrent();
        QPStartupSeq = 0;
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        if (QPIsPrefs) {
            Class pm = objc_getClass("PSURLManager");
            if (pm) {
                SEL sel = @selector(processURL:animated:fromSearch:withCompletion:);
                if (class_getInstanceMethod(pm, sel)) {
                    MSHookMessageEx(pm, sel, (IMP)QPHookedProcessURL, &QPOrigProcessURL);
                }
            }
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.9.0 state-based pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.9.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
