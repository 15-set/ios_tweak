// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v1.2.0 · 修复深层 path 被 %23 剥离误删）
//
// ===== v0.9.0 回顾（已验证有效）=====
//   判别信号 = applicationState + 进程启动经过时长（elapsed）。
//   冷启动/自动重放 state=2 且 t≈0.07s；用户前台点击 state=0 且 t 大得多。
//   v0.9.0 已让杀后台冷启动能跳到正确位置，用户确认通过。
//
// ===== QPSRCompat-15.log 暴露的两个残留问题 =====
//   1)「慢」：冷启动窗口写死 3.0s，目标 URL 一律 hold 到 3s 才 fire。
//      日志 hold t=0.06~0.08 → fire ≈3s，体感约 3 秒延迟。实测 Revamp 远早于 3s 就绪，
//      窗口偏保守。
//   2)「手动打开设置 app 延迟一会自己跳 Tweaks」：
//      决定性证据 = 裸 prefs: 是「手动打开设置」的指纹：
//        pid=75512: prefs:(裸) → prefs:root=General&path=STORAGE_MGMT
//        pid=75513: prefs:(裸) → Prefs:root=Tweaks → 3s 后 fire Tweaks（自动跳！）
//      而所有「用户点击跳转」的进程开头都没有裸 prefs:，直接是带 root URL：
//        75460/75506: prefs:root=...%23N（单条目标）
//        75515/22/24/25: %23N 噪音在前 + 干净目标在后 → fire 后者
//      当前代码只丢掉裸 prefs: 本身，却把它后面跟随的自动重放 URL 当目标 hold 起来再 fire。
//      另外 pid=75513 用户前台点击(state=0)走 PASSTHRU 未递增 seq，旧 hold 没被 supersede，
//      于是 fire 又跳一次 → 「延迟一会自己跳」。
//
// ===== v1.0.0 三处修复 =====
//   1. 启动窗口 3.0s → 1.5s（提速一半；Revamp 实测远早于此就绪）。
//   2. 裸 prefs: 冷启动出现时置 QPAutoOpen 标记；窗口内其后的带 root URL 判定为
//      「手动打开设置的自动重放」，直接 DROP，不 hold 不 fire。
//   3. 前台点击（PASSTHRU）与第二次裸 prefs: 到来时递增 QPStartupSeq，
//      让尚未 fire 的旧 hold 变成 superseded，杜绝「点完后又自己跳」。
//   保留：%23 失效后缀全量剥离、只 fire 窗口内最后一条、applicationState 判别。
//   零干扰基线：不杀进程、不弹窗、不 hook viewDidAppear、不闪退。
//
// ===== QPSRCompat-16.log 暴露的 v1.0.0 误伤（v1.1.0 修复）=====
//   v1.0.0 用裸 prefs: 一刀切 DROP 其后 URL，16.log 里被 DROP 的 3 条全部是
//   prefs:root=General&path=STORAGE_MGMT —— 正是用户要跳的存储页（冷启跳存储失效）。
//   而真正要丢的 15.log 75513 自动重放是无 path 的 Prefs:root=Tweaks。两者区别就是 &path=。
//   13.log DUMP 证实 path=STORAGE_MGMT 能打开 STStorageController（iPhone储存空间页），URL 有效。
//   v1.1.0：裸 prefs: 后的 URL 仅当【无 path】才 DROP；带 &path= 的子页目标一律
//   KEEP path target 放行，走正常 delay→fire。1.5s 窗口与其余逻辑不变。
//
// ===== QPSRCompat-17.log 暴露的 v1.1.0 误伤（v1.2.0 修复）=====
//   出现全新深层 URL：prefs:root=Tweaks%232426&path=DismissAlert%23-85/选择APP%232426
//   旧 QPStripHashSuffix 从第一个 %23 一路删到 & / 结尾，把 path 削成 DismissAlert，
//   丢失 /选择APP 层级 → 跳不到插件的目标子页（用户报「插件又不跳转了」）。
//   v1.2.0：只删 %23 后紧随的数字标记（可带负号），遇 '/' '&' 即停，保留全部 path 层级。
//   日志标记由 REWRITE 改为 REWRITE2，便于真机确认新逻辑生效。
//   注意：17.log 中 pid=78913/78914 冷启动首条为带 path 深层 URL、无裸 prefs: 前缀，
//   被当点击 hold→fire（用户报「手动开设置自动跳到杀后台前页面」）。此类 URL 与
//   用户主动点击（如 78925 存储）在可见信号上不可区分，强行 DROP 会重演 v1.0.0
//   误伤存储的老坑，故本版不改动该逻辑，待用户确认后再定夺。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / TRACE / REWRITE / SKIP_BARE / AUTO_OPEN / DROP auto-replay /
//         KEEP path target / DELAY hold / DELAY fire / DELAY superseded /
//         CANCEL stale hold / PASSTHRU。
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
#define QP_STARTUP_WINDOW 1.5

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static unsigned long QPStartupSeq = 0;   // 冷启动窗口内递增序号：只放最后一条 / 用于取消旧 hold
static BOOL QPAutoOpen = NO;             // 冷启动窗口内出现过裸 prefs: → 手动打开设置，其后 URL 为自动重放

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

// 裸 prefs:（scheme 后无 body）判定 —— 手动打开设置 / 系统冷启动噪音
static BOOL QPIsBarePrefsURL(NSURL *url) {
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString];
    NSUInteger idx = [scheme length] + 1;  // scheme + ':'
    NSString *body = abs.length > idx ? [abs substringFromIndex:idx] : @"";
    return [body length] == 0;
}

// 删除 URL 里每个 %23 及其【紧随的数字标记】（数字可带前导 '-'）。
// 关键（v1.2.0）：只删到第一个非数字字符为止，遇到 '/' 或 '&' 立即停止，
// 保留后续 path 层级。旧版从 %23 一路删到 & / 结尾，把深层 path 削掉：
//   prefs:root=Tweaks%232426&path=DismissAlert%23-85/选择APP%232426
//   旧 -> prefs:root=Tweaks&path=DismissAlert          （丢了 /选择APP，跳不到目标）
//   新 -> prefs:root=Tweaks&path=DismissAlert/选择APP  （层级完整）
static NSURL *QPStripHashSuffix(NSURL *url) {
    NSString *abs = [url absoluteString];
    if (!abs) return nil;
    NSMutableString *m = [abs mutableCopy];
    BOOL changed = NO;
    while (true) {
        NSRange r = [m rangeOfString:@"%23"];
        if (r.location == NSNotFound) break;
        NSUInteger i = r.location + 3;          // 跳过 "%23"
        NSUInteger len = [m length];
        if (i < len && [m characterAtIndex:i] == '-') i++;  // 可选负号（如 %23-85）
        while (i < len) {                        // 仅吞掉连续数字，遇到 '/' '&' 等即停
            unichar c = [m characterAtIndex:i];
            if (c >= '0' && c <= '9') i++;
            else break;
        }
        [m deleteCharactersInRange:NSMakeRange(r.location, i - r.location)];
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

            // 1. 裸 prefs: 处理
            if (QPIsBarePrefsURL(url)) {
                QPLog([NSString stringWithFormat:@"SKIP_BARE t=%.3f %@", elapsed, [url absoluteString] ?: @"-"]);
                if (inStartup) {
                    // 手动打开设置的指纹：标记之，并取消此前 hold 的目标
                    QPAutoOpen = YES;
                    QPLog([NSString stringWithFormat:@"AUTO_OPEN t=%.3f", elapsed]);
                    if (QPStartupSeq > 0) {
                        QPLog([NSString stringWithFormat:@"CANCEL stale hold seq=%lu", QPStartupSeq]);
                        QPStartupSeq++;
                    }
                }
                return;
            }

            NSURL *fixed = QPStripHashSuffix(url);
            if (fixed) {
                use = fixed;
                QPLog([NSString stringWithFormat:@"REWRITE2 %@ -> %@",
                       [url absoluteString] ?: @"-", [use absoluteString] ?: @"-"]);
            }

            // 2. 冷启动窗口 + 非前台
            if (inStartup && appState != UIApplicationStateActive) {
                if (QPAutoOpen) {
                    // v1.1.0：裸 prefs: 之后的 URL 按有无 &path= 区分（16.log 证据）：
                    //   无 path 的顶层页（Prefs:root=Tweaks / BATTERY_USAGE）= 手动开设置时的自动重放 → 丢弃；
                    //   带 path 的明确子页（prefs:root=General&path=STORAGE_MGMT 存储页）= 用户真实跳转 → 放行。
                    //   v1.0.0 一刀切 DROP 误伤了冷启跳存储，本版收窄。
                    NSString *absStr = [use absoluteString] ?: @"";
                    BOOL hasPath = ([absStr rangeOfString:@"path=" options:NSCaseInsensitiveSearch].location != NSNotFound);
                    if (!hasPath) {
                        QPLog([NSString stringWithFormat:@"DROP auto-replay t=%.3f %@", elapsed, absStr]);
                        QPStartupSeq++;   // 作废更早的 hold
                        return;
                    }
                    QPLog([NSString stringWithFormat:@"KEEP path target t=%.3f %@", elapsed, absStr]);
                }
                // 真正的点击跳转：Revamp 尚未注入完成，延迟到窗口末尾；多条只放最后一条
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
            //    有未 fire 的 hold 时递增 seq 让它 superseded，杜绝「点完后又自己跳」
            if (QPStartupSeq > 0) {
                QPLog([NSString stringWithFormat:@"CANCEL stale hold seq=%lu", QPStartupSeq]);
                QPStartupSeq++;
            }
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
        QPAutoOpen = NO;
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
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v1.2.0 state-based pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v1.2.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
