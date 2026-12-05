// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.5.0 · 启动期延迟放行）
//
// ===== 真机日志定位到的真正根因（QPSRCompat-9.log，v0.4.0 段 487-498 行）=====
//   * 同一个 URL `Prefs:root=Tweaks`，结果却不同：
//       - 491 行 CTOR 新进程(pid=71366) 紧接 492 电池 / 493,494 Tweaks 立刻跳转 → 卡一级页，
//         497 行又冒出一个新 CTOR(pid=71369) = Preferences 崩了重启；
//       - 对比 v0.3.0 日志：392 行 Tweaks 卡一级页时，前一行 390 也是 Preferences 刚重启；
//         而 179/442 行 Tweaks 成功进 TweakController 时，进程都是稳定的。
//   * 电池页同理：进程刚启动就跳 → 首次闪退，重启后再跳就好（用户实测「第一次闪退，后面就好了」）。
//   => 根因不是 URL 文本本身，而是【进程刚启动、SettingsRevamp 还没完成 specifier 注入/收纳】，
//      此时 prefs: URL 到达，系统拿不到重组后的页面 ID → 卡一级页，甚至页面加载时崩溃。
//      等 Revamp 就绪（启动后约 2-3 秒）再放行，URL 才能正确落位。
//
// ===== v0.5.0 修复 =====
//   1) 启动期延迟放行：Preferences 进程启动后 STARTUP_WINDOW 秒内收到的 prefs: URL，
//      不立即调用原始 processURL:，而是 dispatch_after 到窗口末尾再调用（保留全部参数与
//      completion），让 Revamp 先完成注入。稳定期的 URL 立即放行，零延迟。
//   2) %23 后缀清理改为全量：root 与 path 里的 %23 失效后缀都剥离（v0.4.0 只清了 root）。
//      零干扰基线延续：不杀进程、不弹窗、不 hook viewDidAppear / 不遍历 specifier。
//
// 实现说明：延迟后要再调用系统原始实现，Logos 的 %orig 只能同步调用，故本版改用
//   MSHookMessageEx 手动 hook 并把原始 IMP 保存到 QPOrigProcessURL，延迟到期后直接调用该 IMP。
//   仍需 Theos/Logos 工程编译（%ctor + substrate），兼容 ElleKit / RootHide。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则连延迟、日志、重写都不做。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / ROUTE / REWRITE / DELAY(hold) / DELAY fire。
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
#define QP_STARTUP_WINDOW 3.0   // 进程启动后这段时间内到达的 prefs: URL 延迟到窗口末尾放行

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;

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
// root 与 path 都会处理（v0.4.0 只处理了第一个 %23，漏掉 path 里的）。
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

            // 启动窗口内：延迟到窗口末尾再放行，等 Revamp 完成 specifier 注入，
            // 解决「Tweaks 卡一级页」与「电池页首次闪退」。稳定期 URL 不延迟。
            if (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW) {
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
        }

        if (QPOrigProcessURL) {
            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, use, animated, fromSearch, completion);
        }
    }
}

%ctor {
    @autoreleasepool {
        QPProcStart = CFAbsoluteTimeGetCurrent();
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
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.5.0 delay pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.5.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
