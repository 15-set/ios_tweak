// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.3.1 · 零干扰稳定版）
//
// 关键结论（多轮真机日志 + 二进制反汇编得出）：
//   1. 方案 A（kill/重启 Preferences）无效且有害：重启后 Revamp 照样重新注入、重新
//      收纳 specifier，冲突依旧；QuickPrefs 冷启动还会重放历史 URL 队列，被反复拦截
//      → 反复 SIGKILL → 闪退。故彻底移除 kill/reopen/弹窗。
//   2. "跳不进去"的根因不在重启/拦截：URL 原样放行后系统仍定位失败 → 问题在
//      specifier 层，不是路由 URL 本身。
//   3. v0.3.0 的 DUMP 取证已完成（见 QPSRCompat-7.log）：Revamp 收纳后，Tweaks 页的
//      specifier identifier 变成了插件显示名（电池周期 / QPSR 跳转兼容 / QuickPrefs …），
//      而 QuickPrefs 保存的旧 ID 是 Tweaks#572 / Tweaks#-85 这种 —— ID 体系被换掉了，
//      所以用旧 ID 定位失败，卡在设置一级页。这是下一版精确路由代理的依据。
//
// v0.3.1 修复（相对 v0.3.0）—— 本版唯一改动：
//   v0.3.0 为取证新增的全局 `PSListController -viewDidAppear:` hook 会在本补丁自己的
//   偏好面板显示时调用 `[ctrl specifiers]`，与 PreferenceLoader 加载 bundle 的流程冲突：
//   点开「QPSR 跳转兼容」页面时 Preferences 直接闪退，日志里连面板的
//   `PREFS specifiers loaded` 都来不及写出。取证已拿到，v0.3.1 移除该全局 hook。
//
// v0.3.1 做什么：
//   * 零干扰（止血）：不杀进程、不弹窗、不拦截 URL、不改导航、不遍历任何 specifier。
//   * 只保留 PSURLManager 的 ROUTE 日志：只读 URL 字符串后 %orig 原样放行，零副作用。
//   * 偏好面板可正常打开，不再闪退。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则不写日志。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log（另有 Media / /tmp / jb 副本）。
// 适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide(隐根) / ElleKit / arm64e / rootless

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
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

// ---------------- Hook：零干扰放行 + 纯只读路由日志 ----------------
%hook PSURLManager
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion {
    if (QPIsPrefs && QPEnabled() && QPIsPrefsURL(url)) {
        NSString *abs = [url absoluteString] ?: @"-";
        QPLog([NSString stringWithFormat:@"ROUTE %@ | scheme=%@ host=%@",
               abs, [url scheme] ?: @"-", [url host] ?: @"-"]);
    }
    %orig;  // 原样放行，两个插件行为与没装补丁一致
}
%end

%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        %init;
        QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.3.1 stable pid=%d bundle=%@ enabled=%@",
               getpid(), bid, QPEnabled() ? @"YES" : @"NO"]);
    }
}
