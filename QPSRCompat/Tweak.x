// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v0.8.0 · 零干扰来源诊断版）
//
// ===== 为什么有这一版 =====
//   v0.5.0~v0.7.0 一直在「冷启动窗口内第几条 URL 是用户点击」上猜，真机日志反复推翻：
//     - v0.6.0：假设第一条是用户点击 → 真机第一条却是 QuickPrefs 自动重放的 Tweaks%23N
//       → 放行它导致「手动开设置自己跳 Tweaks」「跳什么都先去 Tweaks」。
//     - v0.7.0：假设第一条是自动重放 → 真机（QPSRCompat-12.log 583/598）第一条却是
//       General&path=STORAGE_MGMT / Prefs:root=Tweaks（用户点击的目标）→ 被 DROP → 杀后台
//       第一次跳只进设置一级菜单。
//   => 按「到达顺序」判别不可靠。必须拿到能区分来源的客观特征。
//
// ===== v0.8.0 做法 =====
//   零干扰：所有 URL 立即调用系统原始实现放行，不延迟、不丢弃、不改写、不杀进程、不弹窗、
//   不 hook viewDidAppear。唯一动作是记录每条 URL 的完整来源：
//     TRACE  — 进程启动后经过时间、URL、animated/fromSearch、completion 类型、applicationState
//     FRAME  — 调用栈前 14 帧（决定性别：栈里是否出现 QuickPrefs / UIApplication 恢复路径）
//   据此可确定「用户从 QuickPrefs 面板/3D Touch 点击」与「系统冷启动恢复/QuickPrefs 自动重放」
//   的栈特征差异，再做最终精确版。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）；关闭则只记录 CTOR，不记录 TRACE。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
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

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static int QPTraceSeq = 0;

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

// 记录调用栈（来源判别的决定性证据）
static void QPLogStack(NSUInteger limit) {
    @autoreleasepool {
        NSArray *syms = [NSThread callStackSymbols];
        NSUInteger n = [syms count] < limit ? [syms count] : limit;
        for (NSUInteger i = 0; i < n; i++) {
            QPLog([NSString stringWithFormat:@"  FRAME %lu %@", (unsigned long)i, [syms objectAtIndex:i]]);
        }
    }
}

// ---------------- Hook：只记录 + 原样放行 ----------------
static void QPHookedProcessURL(id self, SEL _cmd, NSURL *url, BOOL animated, BOOL fromSearch, id completion) {
    @autoreleasepool {
        if (QPIsPrefs && url && QPEnabled()) {
            CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - QPProcStart;
            NSString *abs = [url absoluteString] ?: @"-";
            NSString *completionClass = completion ? NSStringFromClass([completion class]) : @"nil";
            NSInteger appState = [[UIApplication sharedApplication] applicationState];
            QPTraceSeq++;
            QPLog([NSString stringWithFormat:@"TRACE #%d t=%.3f url=%@ anim=%@ search=%@ completion=%@ state=%ld",
                   QPTraceSeq, elapsed, abs,
                   animated ? @"Y" : @"N", fromSearch ? @"Y" : @"N",
                   completionClass, (long)appState]);
            QPLogStack(14);
        }
        // 零干扰：立即、原样、全参数放行
        if (QPOrigProcessURL) {
            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                self, _cmd, url, animated, fromSearch, completion);
        }
    }
}

%ctor {
    @autoreleasepool {
        QPProcStart = CFAbsoluteTimeGetCurrent();
        QPTraceSeq = 0;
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
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.8.0 diag pid=%d bundle=%@ enabled=%@ orig=%@",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO"]);
        } else {
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v0.8.0 pid=%d bundle=%@ role=SB",
                   getpid(), bid]);
        }
    }
}
