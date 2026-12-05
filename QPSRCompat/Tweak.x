// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.6.0 · 冷启动去重放行）
//
// ===== 真机日志定位（QPSRCompat-10.log v0.5.0 段 499-534 行）=====
//   v0.5.0 的延迟放行消除了闪退，但杀后台后第一次跳转仍落到系统页（设置首页/电池页），
//   第二次点才正常。看日志：
//     503 REWRITE Tweaks%23704 -> Tweaks      startup=0.07   ← 用户真正点的 Tweaks（第一个）
//     504 DELAY 0.07s hold prefs:root=Tweaks
//     505 ROUTE General&path=STORAGE_MGMT     startup=0.07   ← 冷启动重放噪音
//     506 DELAY 0.07s hold General
//     507 ROUTE Prefs:root=BATTERY_USAGE      startup=2.71   ← 冷启动重放噪音
//     508 DELAY 2.71s hold BATTERY_USAGE
//     509/510/511 DELAY fire 三条【几乎同时】放行 → 系统连续处理三次跳转，
//          最后一条 BATTERY_USAGE 覆盖前面 → 落到电池页（用户看到的"系统级页面"）。
//     512 ROUTE Prefs:root=Tweaks startup=5.26 → 第二次单点、单 URL、立即放行 → 正常。
//     523+ 全部 ROUTE 立即放行 → 不杀后台就一直正常。
//   => 3 秒时 Revamp 已就绪（否则系统跳不到电池页），问题不是时机，而是【重放的多个 URL
//      被一起放行、互相覆盖】。QuickPrefs 冷启动会一次性重放一批历史 URL，第一个才是用户真正点的。
//
// ===== v0.6.0 修复 =====
//   冷启动窗口内【只放行第一个 prefs: URL】（延迟到窗口末尾 fire，等 Revamp 就绪），
//   其余重放噪音 URL 全部丢弃（DROP，不 fire、不 %orig），避免互相覆盖。
//   窗口结束、进程稳定后：所有 URL 立即 %orig 放行（与不装补丁一致）。
//   这样杀后台后第一遍就能直接跳到用户点的目标页，不再落到设置首页/电池页。
//
//   继承 v0.5.0：%23 失效后缀全量剥离（root + path）；启动期延迟用 MSHookMessageEx
//   保存 orig IMP 实现；零干扰基线（不杀进程、不弹窗、不 hook viewDidAppear、不闪退）。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则连延迟、日志、重写都不做。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / ROUTE / REWRITE / DELAY(hold) / DELAY fire / DROP。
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
#define QP_STARTUP_WINDOW 3.0   // 进程启动后这段时间内到达的 prefs: URL 参与冷启动去重

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static BOOL QPStartupConsumed = NO;  // 冷启动窗口内是否已消费（放行）了第一个 URL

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

            // 冷启动窗口：只放行第一个 URL（用户真正点的），其余重放噪音丢弃，
            // 避免多个 URL 延迟后同时 fire 互相覆盖（跳到设置首页/电池页）。
            if (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW) {
                if (QPStartupConsumed) {
                    QPLog([NSString stringWithFormat:@"DROP %@ (startup noise, elapsed=%.2f)",
                           [use absoluteString] ?: @"-", elapsed]);
                    return;  // 不 fire、不 %orig，吞掉重放噪音
                }
                QPStartupConsumed = YES;
                NSURL *held = [use copy];
                id heldCompletion = [completion copy];
                double wait = QP_STARTUP_WINDOW - elapsed;
                if (wait < 0.25) wait = 0.25;
                QPLog([NSString stringWithFormat:@"DELAY %.2fs hold %@", elapsed, [held absoluteString] ?: @"-"]);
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
        QPStartupConsumed = NO;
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
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.6.0 dedup pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.6.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
