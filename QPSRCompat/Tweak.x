// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.4.0 · %23 后缀修复）
//
// 真机日志定位到的精确根因（QPSRCompat-7/8.log）：
//   * Prefs:root=Tweaks                    -> 成功进 Tweaks 页（DUMP TweakController）
//   * Prefs:root=BATTERY_USAGE             -> 成功进电池页（DUMP BatteryUIController）
//   * prefs:root=General&path=STORAGE_MGMT -> 成功进储存空间页
//   * prefs:root=Tweaks%23-85              -> 卡在设置一级页（DUMP 仍是 PSUIPrefsListController）
//   唯一变量是 `%23`。QuickPrefs 配置项填的 ID 形如 `Tweaks#572` / `Tweaks#-85`，它用
//   URLFragmentAllowedCharacterSet 编码（# 不在集合内）→ `%23`，随后拼进 prefs:root=%@：
//     prefs:root=Tweaks%23572
//   iOS 路由时把整个 `Tweaks#572`（未解码）当成页面 ID 去查，自然找不到 → 停在设置一级页；
//   而纯 `Prefs:root=Tweaks` 用 `Tweaks` 做 ID，能命中（日志已证实）。
//
// v0.4.0 修复：在 PSURLManager processURL: 放行前，把 root 值里 `%23` 及其后面的失效后缀
//   （直到 & 或结尾）整段去掉，使 URL 变成 prefs:root=Tweaks —— 与已验证成功的 URL 完全一致。
//   不做「%23 -> #」的简单解码，因为 prefs: 是自定义 scheme，iOS 未必把 # 当 fragment 忽略；
//   直接去掉后缀最稳。其他参数（&path=...）与百分号编码（空格、中文）原样保留。
//
// 效果：带 # 的 item 现在能进到 Tweaks 页（不再卡一级页）。DUMP 显示 Revamp 收纳后
//   TweakController 的 identifier 已变成插件显示名，故 `#572` 这类旧数字 ID 本来也定位不到
//   具体插件；先进到 Tweaks 页是当前可达的最佳结果。
//
// 零干扰基线（延续 v0.3.1，绝不回退）：
//   * 不杀进程、不弹窗、不 hook viewDidAppear、不遍历 specifier —— 绝不闪退。
//   * 只 hook PSURLManager 一个方法；不匹配时 %orig 原样放行，行为与没装补丁一致。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则连日志和重写都不做。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log（CTOR / ROUTE / REWRITE 前缀）。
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

// 把 root 值里 `%23` 及其后的失效后缀（#572 / #-85 这类）整段删掉，
// 直到下一个 `&`（保留 path 等其他参数）或字符串结尾。
// prefs:root=Tweaks%23572        -> prefs:root=Tweaks
// prefs:root=Tweaks%23-85&path=X -> prefs:root=Tweaks&path=X
static NSURL *QPStripHashSuffix(NSURL *url) {
    NSString *abs = [url absoluteString];
    if (!abs) return nil;
    NSRange r = [abs rangeOfString:@"%23"];
    if (r.location == NSNotFound) return nil;
    NSUInteger start = r.location;
    NSUInteger end = start;
    NSUInteger len = [abs length];
    while (end < len && [abs characterAtIndex:end] != '&') end++;
    NSString *fixed = [abs stringByReplacingCharactersInRange:NSMakeRange(start, end - start) withString:@""];
    if ([fixed length] == 0) return nil;
    NSURL *u = [NSURL URLWithString:fixed];
    return u;
}

// ---------------- Hook ----------------
%hook PSURLManager
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion {
    NSURL *use = url;
    if (QPIsPrefs && QPEnabled() && QPIsPrefsURL(url)) {
        NSString *abs = [url absoluteString] ?: @"-";
        NSURL *fixed = QPStripHashSuffix(url);
        if (fixed) {
            QPLog([NSString stringWithFormat:@"REWRITE %@ -> %@", abs, [fixed absoluteString] ?: @"-"]);
            use = fixed;
        } else {
            QPLog([NSString stringWithFormat:@"ROUTE %@ | scheme=%@ host=%@",
                   abs, [url scheme] ?: @"-", [url host] ?: @"-"]);
        }
    }
    %orig(use, animated, fromSearch, completion);
}
%end

%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        %init;
        QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.4.0 fix pid=%d bundle=%@ enabled=%@",
               getpid(), bid, QPEnabled() ? @"YES" : @"NO"]);
    }
}
