// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.3.0 · 零干扰 + 诊断）
//
// 关键结论（多轮真机日志 + 二进制反汇编得出）：
//   1. 方案 A（kill/重启 Preferences）无效且有害：重启后 Revamp 照样重新注入、重新
//      收纳 specifier，冲突依旧；QuickPrefs 冷启动还会重放历史 URL 队列，被反复拦截
//      → 反复 SIGKILL → 闪退。日志 43-69 行已证实。故 v0.3.0 彻底移除 kill/reopen/弹窗。
//   2. "跳不进去"的根因不在重启/拦截：日志第 69 行 `Prefs:root=Tweaks -> passthrough`
//      证明 URL 原样放行后系统仍定位失败 → 问题在 specifier 层，不是路由 URL 本身。
//   3. QuickPrefs 二进制串证实它用 `prefs:root=<页面ID>&path=<子页ID>` 跳转，页面 ID
//      来自 Path Finder 读到的 specifier identifier（"This is the identifier of this
//      page/subpage..."，格式串 prefs:root=%@ / &path=%@ / /%@，含百分号编码；日志里的
//      Tweaks / Tweaks%23572(Tweaks#572) / BATTERY_USAGE / STORAGE_MGMT 就是这些 ID）。
//   4. Revamp 二进制证实它 hook 了 PSListController 的 specifiers / setSpecifiers: /
//      processSpecifiers: / splitSpecifiers:sIndex:tIndex:specifierCount: /
//      insertNewSpecifiers，把 specifier 收纳重组 → 改掉了 QuickPrefs 保存的 identifier。
//      它的符号被 strip、hook 到系统类，静态逆向拿不到"改成了什么"，必须运行时取证。
//
// v0.3.0 做什么：
//   * 零干扰（止血）：不杀进程、不弹窗、不拦截 URL、不改导航。所有 prefs: URL 一律
//     %orig 放行，两个插件行为与"没装本补丁"一致 —— 绝不再闪退、不再循环重启。
//   * 诊断（为方案 B 取证）：hook PSListController -viewDidAppear:，页面显示后把
//     Revamp 重组后的真实 specifier identifier 列表 dump 到日志（DUMP 前缀，按页面去重）。
//     拿到一次日志即可看清 Tweaks / BATTERY_USAGE 页的 identifier 被 Revamp 改成了什么，
//     下一版据此做精确的路由代理修复。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则连诊断日志也不写。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log（另有 Media / /tmp / jb 副本）。
// 适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide(隐根) / ElleKit / arm64e / rootless

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <unistd.h>

#define QP_PREFS_BUNDLE  @"com.apple.Preferences"
#define QP_SB_BUNDLE     @"com.apple.springboard"
#define QP_DEFAULTS      @"com.netskao.qpsrcompat"
#define QP_KEY_ENABLED   @"Enabled"

static BOOL QPIsPrefs = NO;

@interface PSURLManager : NSObject
+ (instancetype)sharedManager;
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion;
@end

@interface PSListController : UIViewController
- (id)specifiers;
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

// ---------------- 诊断：dump Revamp 重组后的 specifier identifier ----------------
static NSMutableSet *QPDumpedPages = nil;

static void QPDumpController(PSListController *ctrl) {
    if (!QPIsPrefs || !QPEnabled() || !ctrl) return;
    @try {
        NSString *cls = NSStringFromClass([ctrl class]) ?: @"-";
        NSString *title = [ctrl respondsToSelector:@selector(title)] ? ([ctrl title] ?: @"-") : @"-";
        id raw = [ctrl specifiers];  // Revamp hook 后返回的是重组后的列表
        NSArray *specs = [raw isKindOfClass:[NSArray class]] ? raw : nil;
        NSUInteger cnt = specs ? [specs count] : 0;

        // 按 类名|标题|数量 去重，避免页面反复出现刷屏
        NSString *key = [NSString stringWithFormat:@"%@|%@|%lu", cls, title, (unsigned long)cnt];
        if (!QPDumpedPages) QPDumpedPages = [NSMutableSet set];
        if ([QPDumpedPages containsObject:key]) return;
        [QPDumpedPages addObject:key];

        NSMutableString *s = [NSMutableString stringWithFormat:@"DUMP ctrl=%@ title=%@ count=%lu",
                              cls, title, (unsigned long)cnt];
        if (!specs) {
            [s appendString:@" specifiers=UNAVAILABLE"];
        } else {
            for (id sp in specs) {
                @try {
                    NSString *iden = @"-", *nm = @"-", *cell = @"-";
                    if ([sp respondsToSelector:@selector(identifier)]) iden = [sp identifier] ?: @"-";
                    if ([sp respondsToSelector:@selector(name)]) nm = [sp name] ?: @"-";
                    [s appendFormat:@"\n  id=%@ | name=%@", iden, nm];
                } @catch (NSException *e) { }
            }
        }
        QPLog(s);
    } @catch (NSException *e) {
        QPLog([NSString stringWithFormat:@"DUMP ERROR %@", e]);
    }
}

// ---------------- Hook：零干扰放行 + 路由日志 ----------------
%hook PSURLManager
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion {
    if (QPIsPrefs && QPIsPrefsURL(url) && QPEnabled()) {
        NSString *abs = [url absoluteString] ?: @"-";
        QPLog([NSString stringWithFormat:@"ROUTE %@ | scheme=%@ host=%@",
               abs, [url scheme] ?: @"-", [url host] ?: @"-"]);
    }
    %orig;  // 原样放行，两个插件行为与没装补丁一致
}
%end

// 页面显示后 dump 它自己的 specifier（拿 Revamp 重组后的真实 identifier）
%hook PSListController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    QPDumpController(self);
}
%end

%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        QPDumpedPages = [NSMutableSet set];
        %init;
        QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.3.0 diagnostic pid=%d bundle=%@ enabled=%@",
               getpid(), bid, QPEnabled() ? @"YES" : @"NO"]);
    }
}
