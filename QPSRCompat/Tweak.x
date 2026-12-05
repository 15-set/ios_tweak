// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.7.0 · 丢弃冷启动自动重放首条）
//
// ===== 真机日志定位（QPSRCompat-11.log v0.6.0 段 552-580 行）=====
//   v0.6.0 假设「冷启动窗口内第一条 URL 是用户真正点的」，被真机推翻：
//     553 CTOR v0.6.0 pid=72166
//     554 REWRITE Tweaks%23-85 -> Tweaks  startup=0.08  ← QuickPrefs 冷启动【自动重放】首条
//     555 DELAY 0.08s hold Tweaks
//     556 DELAY fire Tweaks                            ← v0.6.0 误把它当用户点击放行 → 自动跳 Tweaks
//     560 REWRITE Tweaks%23695 -> Tweaks  startup=0.06  ← 又是自动重放首条
//     562 ROUTE General&path=STORAGE_MGMT → DROP        ← 用户真正点的目标反而被丢
//     564 DELAY fire Tweaks                            ← 于是「跳什么都先去 Tweaks」
//     578 REWRITE Tweaks%23-85 → hold → 580 fire       ← 手动点开设置也延时后自己跳 Tweaks
//   => 每次 Preferences 进程冷启动，QuickPrefs 都会自动重放一条 prefs:root=Tweaks%23数字
//      （带旧 ID 后缀），它【永远是窗口内第一条】；用户真正点击的目标在它之后到达。
//
// ===== v0.7.0 修复 =====
//   冷启动窗口（进程启动后 3 秒）内按到达顺序处理：
//     #1  → 无条件 DROP（QuickPrefs 自动重放的 Tweaks%23N，不是用户点击）
//     #2  → 视为用户真实点击，延迟到窗口末尾 fire（等 Revamp 注入 specifier 完成）
//     #3+ → DROP（其余重放噪音，避免多 URL 同时放行互相覆盖）
//   稳定期（elapsed >= 窗口）：所有 URL 立即调用原始实现放行，零延迟、零干扰。
//   这样：手动打开设置不会再自己跳 Tweaks；杀后台后点任意目标都能跳到该目标。
//
//   继承 v0.5.0/v0.6.0：%23 失效后缀全量剥离（root + path）；启动期延迟用 MSHookMessageEx
//   保存 orig IMP 实现；零干扰基线（不杀进程、不弹窗、不 hook viewDidAppear、不闪退）。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则连延迟、日志、重写都不做。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / ROUTE / REWRITE / DELAY(hold) / DELAY fire / DROP(auto #1) / DROP(tap #N)。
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
#define QP_STARTUP_WINDOW 3.0   // 进程启动后这段时间内到达的 prefs: URL 参与冷启动判别

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static int QPStartupCount = 0;   // 冷启动窗口内已到达的 prefs: URL 计数：#1 自动重放，#2 用户点击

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

static BOOL QPIsPrefsURL(NSURL *url) {
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString];
    NSString *body = abs.length > ([scheme length] + 1) ? [abs substringFromIndex:([scheme length] + 1)] : @"";
    return [body length] > 0;
}

// 把 URL 里【所有】%23 及其后的失效后缀（#572 / #-85 这类）整段删掉，直到下一个 & 或结尾。
//   prefs:root=Tweaks%23572&path=X%23-85 -> prefs:root=Tweaks&path=X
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
        NSURL *use = url;
        BOOL handled = QPIsPrefs && QPEnabled() && QPIsPrefsURL(url);

        if (handled) {
            NSString *abs = [url absoluteString] ?: @"-";
            NSURL *fixed = QPStripHashSuffix(url);
            if (fixed) {
                use = fixed;
                QPLog([NSString stringWithFormat:@"REWRITE %@ -> %@ startup=%.2f",
                       abs, [use absoluteString] ?: @"-", elapsed]);
            } else {
                QPLog([NSString stringWithFormat:@"ROUTE %@ | scheme=%@ host=%@ startup=%.2f",
                       abs, [url scheme] ?: @"-", [url host] ?: @"-", elapsed]);
            }

            // 冷启动窗口：#1 是 QuickPrefs 自动重放的 Tweaks%23N（非用户点击），丢弃；
            // #2 才是用户真实点击，延迟到窗口末尾放行；#3+ 是重放噪音，全部丢弃。
            // 这样既不会「手动开设置就自己跳 Tweaks」，也能让用户点的目标在冷启动后正确落地。
            if (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW) {
                QPStartupCount++;
                if (QPStartupCount == 1) {
                    QPLog([NSString stringWithFormat:@"DROP %@ (auto #1, elapsed=%.2f)",
                           [use absoluteString] ?: @"-", elapsed]);
                    return;  // QuickPrefs 自动重放首条，吞掉
                }
                if (QPStartupCount > 2) {
                    QPLog([NSString stringWithFormat:@"DROP %@ (tap #%d extra, elapsed=%.2f)",
                           [use absoluteString] ?: @"-", QPStartupCount, elapsed]);
                    return;  // 其余重放噪音，吞掉
                }
                // #2：用户真实点击 → 延迟到 Revamp 就绪后 fire
                NSURL *held = [use copy];
                id heldCompletion = [completion copy];
                double wait = QP_STARTUP_WINDOW - elapsed;
                if (wait < 0.25) wait = 0.25;
                QPLog([NSString stringWithFormat:@"DELAY %.2fs hold %@ (tap #2)", elapsed, [held absoluteString] ?: @"-"]);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        QPLog([NSString stringWithFormat:@"DELAY fire %@", [held absoluteString] ?: @"-"]);
                        if (QPOrigProcessURL) {
                            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                                self, _cmd, held, animated, fromSearch, heldCompletion);
                        }
                    }
                });
                return;
            }
            // 稳定期：立即放行，零延迟
        }

        if (QPOrigProcessURL) {
            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, use, animated, fromSearch, completion);
        }
    }
}

%ctor {
    @autoreleasepool {
        QPProcStart = CFAbsoluteTimeGetCurrent();
        QPStartupCount = 0;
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
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.7.0 dedup2 pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.7.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
