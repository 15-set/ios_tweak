/*
 BXEdgeSwipeBack v3.0.0

 Two plain UIPanGestureRecognizers installed on every UIWindow:
   - right-edge mode: start inside the right edge band, swipe right -> left
   - global mode: start anywhere, swipe left -> right

 Both delegate back to the original Bottom-x white-bar action: BXRouter +routeTap.
 No private headers and no method hooks.

 Logs are appended to a real file so they can be found in a file manager:
   /var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   /var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   <app sandbox>/Documents/BXEdgeSwipeBack.log
*/

#import <UIKit/UIKit.h>
/* v62: WebKit is intentionally NOT imported/linked. WKWebView is resolved at
 * runtime via objc_getClass so the tweak carries no LC_LOAD_DYLIB on WebKit.
 * A hard WebKit dependency can fail to load inside restricted system apps
 * (e.g. Files / com.apple.DocumentsApp), which would prevent the whole dylib
 * - and thus our constructor / PROBE - from ever running there. */
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <math.h>
#include <dlfcn.h>
#include <string.h>
#include <stdlib.h>
#include <mach-o/dyld.h>
#include <notify.h>

static const char kBXInstalledKey   = 'i';
static const char kBXStartKey       = 's';
static const char kBXStartScreenKey = 'S';  /* v40: start point in screen physical coords */
static const char kBXModeKey        = 'm';
static const char kBXPanKey         = 'p';
static const char kBXScrollViewKey  = 'c';
static const char kBXStartOffsetKey = 'o';
static const char kBXHitVCKey       = 'h';
static const char kBXConsumedKey    = 'n';  /* this physical gesture already produced a decision */
static const char kBXFilesNativePanKey = 'f';  /* v60: PanCake-style native pan on top VC view */
static const char kBXFilesNavRefKey    = 'N';  /* v60: nav ref stored on the native pan */

/* v60: set to YES once the native PanCake-style pan is installed inside the
 * Files app. While it is installed our window pan yields there (the native
 * pan drives the pop), preventing a double back. If installation fails we
 * stay NO and the original window-pan path remains the fallback. */
static BOOL sBXFilesNativePanInstalled = NO;

static NSString *const kBXDomain = @"com.colorblack.bottomx";

static const NSInteger kBXModeEdge   = 1;
static const NSInteger kBXModeGlobal = 2;

/* Fixed tuning: no sliders needed. */
static const CGFloat kBXEdgeBand        = 56.0;
static const CGFloat kBXTriggerDistance = 52.0;  /* original feel restored (was 90 in v7) */
static const CGFloat kBXVelocityGate    = 220.0; /* original velocity gate restored */
static const CGFloat kBXDirectionRatio  = 1.35;  /* mild horizontal-dominance hint, not a hard gate */

/* v15: a quick follow-up swipe must not be swallowed. Two changes:
 * 1) fire on Changed as soon as the finger crosses this shorter gate, so a
 *    fast short swipe returns immediately instead of being dropped until the
 *    longer 52px gate is reached on a later Changed/Ended callback.
 * 2) shorten the pop/dismiss animation so the next swipe is accepted sooner. */
static const CGFloat kBXChangedTriggerDist = 36.0;
static const NSTimeInterval kBXPopDuration = 0.08;

static CFAbsoluteTime sLastFire = 0;
static CFAbsoluteTime sOurPopAt = 0;   /* when WE started a pop: ignore our own transition */
static NSArray *sNotificationTokens = nil;
static UIPanGestureRecognizer *sCurrentPan = nil;

/* One physical swipe must never produce two back steps. The old 0.8s value
 * was a leftover from when "two levels" was blamed on gesture stacking; the
 * real cause (popping the outer nav) was fixed in v11. 0.8s was longer than a
 * normal follow-up swipe (~0.6-0.7s), so consecutive backs felt laggy. 0.15s
 * is far below human swipe cadence - consecutive backs feel continuous - yet
 * still blocks two pan recognizers ending in the same instant from firing
 * twice. */
static const NSTimeInterval kBXBackCooldown = 0.15;

static BOOL BXDebugLog(void);

/* ---------------- logging ---------------- */

static BOOL BXAppendText(NSString *path, NSString *text) {
    if (!path.length) return NO;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        if (attr) {
            unsigned long long size = [attr[NSFileSize] unsignedLongLongValue];
            if (size > 256 * 1024) {
                /* rotate by truncating */
                if (![data writeToFile:path atomically:NO]) return NO;
                return YES;
            }
        } else if (![fm createFileAtPath:path contents:nil attributes:nil]) {
            return NO;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return NO;
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

static NSArray *BXLogCandidates(void) {
    return @[
        /* v61: write to EVERY writable candidate, not just the first one.
         * Different apps have different sandboxes: a sandboxed app such as the
         * Files app often cannot reach /var/mobile/Media but CAN write its own
         * container Documents, while an unsandboxed app can write the shared
         * paths. Writing all of them means the Files app's lines always land
         * in a file we can actually read. */
        @"/var/jb/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/mobile/Media/BXEdgeSwipeBack.log",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BXEdgeSwipeBack.log"]
    ];
}

static NSString *BXLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *candidates = BXLogCandidates();
        for (NSString *candidate in candidates) {
            if (BXAppendText(candidate, @"")) { path = candidate; break; }
        }
        if (!path) path = candidates.lastObject;
    });
    return path;
}

static void BXLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [[NSDate date] description], msg];
    /* v61: fan out to all writable paths so the sandbox-restricted Files app
     * is visible in at least one log the user can open. */
    for (NSString *candidate in BXLogCandidates()) {
        BXAppendText(candidate, line);
    }
    if (BXDebugLog()) {
        NSLog(@"[BXEdgeSwipeBack] %@", msg);
    }
}

/* ---------------- preferences ---------------- */

/* v69-switch: 开关权威读取。
 * 沙盒 App 里 CFPreferencesCopyAppValue 拿到的是 cfprefsd 的空/旧缓存，
 * 而设置页写入端已把值落盘到共享 plist。故开关一律文件优先：
 * 逐路径找 key，命中即用；全部没有才回落到 cfprefsd（先强制 synchronize）。
 * 只读这两个布尔开关，黑名单读取路径完全不碰。 */
static BOOL BXSwitchBool(NSString *key, BOOL defaultValue) {
    if (!key.length) return defaultValue;
    for (NSString *path in @[
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        id obj = dict[key];
        if (obj) return [obj boolValue];
    }
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    BOOL result = defaultValue;
    if (cfKey && cfDomain) {
        CFPreferencesAppSynchronize(cfDomain);
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            if (CFGetTypeID(value) == CFBooleanGetTypeID()) result = CFBooleanGetValue((CFBooleanRef)value);
            else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t n = 0;
                if (CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &n)) result = (n != 0);
            }
            CFRelease(value);
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);
    return result;
}

static BOOL BXPrefBool(NSString *key, BOOL defaultValue) {
    if (!key.length) return defaultValue;

    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDomain) {
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            BOOL result = defaultValue;
            if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
                result = CFBooleanGetValue((CFBooleanRef)value);
            } else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t n = 0;
                if (CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &n)) result = (n != 0);
            }
            CFRelease(value);
            CFRelease(cfKey);
            CFRelease(cfDomain);
            return result;
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);

    BOOL foundAnyFile = NO;
    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        foundAnyFile = YES;
        id obj = dict[key];
        if (obj) return [obj boolValue];
        break;
    }
    return foundAnyFile ? defaultValue : YES;
}

static BOOL BXDebugLog(void) {
    return BXPrefBool(@"DebugLog", NO);
}

/* v71: 用户可调滑条，默认 1.0 完全复现 v64 手感。
 *   BackSpeed    -> 返回动画速度：调低=过渡变慢，调高=过渡更快（时长 = 0.08 / speed）
 *   GestureRange -> 需要滑动的距离：调低=小幅即触发，调高=必须滑够距离（不再认速度捷径）
 * 只在有手势时读取，事件驱动：没有定时器、没有轮询、没有常驻线程，
 * App 空闲时零开销；并且最多每秒读一次。 */
static double BXPrefDouble(NSString *key, double fallback) {
    if (!key.length) return fallback;

    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDomain) {
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            double result = fallback;
            if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &result);
            }
            CFRelease(value);
            CFRelease(cfKey);
            CFRelease(cfDomain);
            return result;
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);

    /* 沙盒 App 读不到 cfprefsd 域时退回读共享 plist（路径同 BXPrefBool） */
    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        id obj = dict[key];
        if ([obj isKindOfClass:[NSNumber class]]) return [obj doubleValue];
    }
    return fallback;
}

static double sBXAnimScale = 1.0;
static double sBXRangeScale = 1.0;
static CFAbsoluteTime sBXSliderReadAt = 0;

static void BXReloadSliderPrefs(void) {
    double speed = BXPrefDouble(@"BackSpeed", 1.0);
    double range = BXPrefDouble(@"GestureRange", 1.0);
    if (speed < 0.1) speed = 0.1;
    if (speed > 3.0) speed = 3.0;
    if (range < 0.5) range = 0.5;
    if (range > 4.0) range = 4.0;
    sBXAnimScale = speed;
    sBXRangeScale = range;
    sBXSliderReadAt = CFAbsoluteTimeGetCurrent();
}

static void BXEnsureSliderPrefs(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sBXSliderReadAt == 0 || (now - sBXSliderReadAt) > 1.0) BXReloadSliderPrefs();
}

/* v77: 一次性把黑名单/白名单两个数组读出来（原来是两个键各读一遍，
 * 走文件回退时同一份 plist 要解析两次）。读取路径与 BXPrefBool /
 * BXPrefDouble 完全一致：先 cfprefsd 域，两个键都拿不到再退回共享 plist
 * 文件——沙箱 App 有时拿不到别的 App 的域。数组/集合都认。 */
static NSUInteger sBXBlackN = 0, sBXWhiteN = 0;
static NSInteger sBXBlackSrc = -1;   /* 0=cfprefsd 1=plist 文件 -1=没读到 */
static NSArray *sBXBlackIDs = nil;
static NSArray *sBXWhiteIDs = nil;

static NSArray *BXIDsFromValue(id raw) {
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)raw) {
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
        }
    } else if ([raw isKindOfClass:[NSSet class]]) {
        for (id item in (NSSet *)raw) {
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
        }
    } else if ([raw isKindOfClass:[NSString class]]) {
        /* 原版页面可能把黑名单存成一个逗号/分号/换行分隔的字符串 */
        for (NSString *part in [(NSString *)raw
                componentsSeparatedByCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@",;\n "]]) {
            if (part.length) [out addObject:part];
        }
    }
    return out;
}

static NSDictionary *BXLoadBlockPrefs(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfDomain) {
        CFStringRef keys[2] = {
            CFStringCreateWithCString(NULL, "UserBlocklist", kCFStringEncodingUTF8),
            CFStringCreateWithCString(NULL, "UserWhitelist", kCFStringEncodingUTF8)
        };
        for (int i = 0; i < 2; i++) {
            if (!keys[i]) continue;
            CFPropertyListRef value = CFPreferencesCopyAppValue(keys[i], cfDomain);
            if (value) {
                NSArray *ids = BXIDsFromValue((__bridge id)value);
                if (ids.count) out[(__bridge NSString *)keys[i]] = ids;
                CFRelease(value);
            }
            CFRelease(keys[i]);
        }
        CFRelease(cfDomain);
    }
    if (out.count) { sBXBlackSrc = 0; return out; }

    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        NSArray *black = BXIDsFromValue(dict[@"UserBlocklist"]);
        NSArray *white = BXIDsFromValue(dict[@"UserWhitelist"]);
        if (black.count) out[@"UserBlocklist"] = black;
        if (white.count) out[@"UserWhitelist"] = white;
        if (out.count) { sBXBlackSrc = 1; break; }
    }
    if (!out.count) sBXBlackSrc = -1;
    return out;
}

/* ---------------- v77: 黑名单（按 App 停用整个插件） ----------------
 *
 * 判定优先级（与设置面板「黑名单」页面写入的键一致）：
 *   1. bid 在 UserWhitelist 里  -> 放行（用户手动恢复过的 App）
 *   2. bid 在 UserBlocklist 里  -> 屏蔽
 *   3. 都没写                    -> 默认：系统 App 屏蔽，其它 App 放行
 * 第 3 条就是「安装自带默认配置：系统 App 默认不生效」——用代码默认值实现，
 * 不预置 plist，所以升级、重装、用户清缓存后默认值依然在，也不会覆盖用户改动。
 *
 * 只在手势回调 / 装识别器的瞬间读取，结果缓存 1 秒；没有定时器、没有轮询、
 * 没有常驻线程，被屏蔽的 App 里连识别器都不会挂上去，后台零开销。 */
static BOOL BXBundleLooksSystem(NSString *bid) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return YES;
    return [bid hasPrefix:@"com.apple."];
}

/* 日志里直接打印黑名单内容（截断到 200 字符），这样「屏蔽了没生效」一眼就能看出
 * 到底写进去的是哪个 bundle id——重签名 App 的 id 经常和 App Store 版不一样。 */
static NSString *BXIDListDump(NSArray *a) {
    if (![a isKindOfClass:[NSArray class]] || a.count == 0) return @"(none)";
    NSString *s = [a componentsJoinedByString:@","];
    return s.length > 200 ? [s substringToIndex:200] : s;
}

/* ---------------- v82: 黑名单的第二条投递通道 ----------------
 * 沙箱 App 经常读不到插件的偏好域（日志 src=-1 就是这种）：cfprefsd 不给非本域
 * 的 App 返回，共享 plist 文件也在沙箱外。读不到就等于黑名单为空，那个 App 里
 * 插件照旧生效——这就是「屏蔽了还能返回」的主因。
 * 补一条不依赖偏好文件的通道：
 *   App 启动 -> 发一次 .req；SpringBoard 收到就把手上的黑名单用 .set 广播出来；
 *   设置里改动 -> 面板发 Darwin 通知，SpringBoard 收到立刻重播 .set；
 *   App 收到 .set 就缓存在内存，判定时偏好读不到就用缓存。
 * 全部由事件驱动：没有定时器、没有轮询、没有常驻线程，后台零开销。 */
static NSString *const kBXBLReq     = @"com.colorblack.bottomx.bl.req";
static NSString *const kBXBLSet     = @"com.colorblack.bottomx.bl.set";
static NSString *const kBXBLDiag    = @"com.colorblack.bottomx.bl.diag";
static NSString *const kBXBLChanged = @"com.colorblack.bottomx.settings.changed";

static NSSet *sBXDistBlack = nil;
static NSSet *sBXDistWhite = nil;
static BOOL sBXDistBooted = NO;
static BOOL sBXDistIsSB = NO;
static int sBXDistAsks = 0;
static CFAbsoluteTime sBXDistAskAt = 0;

static NSString *BXTrimID(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return nil;
    NSString *t = [s stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return t.length ? t.lowercaseString : nil;
}

static NSSet *BXNormalizedIDSet(NSArray *a) {
    NSMutableSet *out = [NSMutableSet set];
    if (![a isKindOfClass:[NSArray class]]) return out;
    for (id item in a) {
        NSString *t = BXTrimID(item);
        if (t) [out addObject:t];
    }
    return out;
}

static NSString *BXSelfBundle(void) {
    return [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
}

/* iOS 的 SDK 头里不声明 Distributed 通知中心（只在 macOS 上有），但 CoreFoundation
 * 里这个符号是存在的，所以按指针取，取不到就整条广播通道自动不启用，退回 Darwin
 * 通知 + 重读偏好那条路。这样既不会编译失败，也不会链接失败。 */
typedef CFNotificationCenterRef (*BXDistCenterFn)(void);

static CFNotificationCenterRef BXBLDistributedCenter(void) {
    static BXDistCenterFn fn = NULL;
    static BOOL searched = NO;
    if (!searched) {
        searched = YES;
        fn = (BXDistCenterFn)dlsym(RTLD_DEFAULT, "CFNotificationCenterGetDistributedCenter");
    }
    return fn ? fn() : NULL;
}

static void BXBLPost(NSString *name, NSDictionary *payload) {
    CFNotificationCenterRef d = BXBLDistributedCenter();
    if (!d) return;
    CFNotificationCenterPostNotification(d, (__bridge CFStringRef)name, NULL,
                                         (__bridge CFDictionaryRef)(payload ?: @{}), true);
}

static void BXBLBroadcast(void) {
    NSDictionary *prefs = BXLoadBlockPrefs();
    NSArray *black = prefs[@"UserBlocklist"] ?: @[];
    NSArray *white = prefs[@"UserWhitelist"] ?: @[];
    if (black.count) sBXDistBlack = BXNormalizedIDSet(black);
    if (white.count) sBXDistWhite = BXNormalizedIDSet(white);
    BXBLPost(kBXBLSet, @{ @"black": black, @"white": white });
    BXLog(@"v82: broadcast black=%lu white=%lu src=%ld ids=%@",
          (unsigned long)black.count, (unsigned long)white.count,
          (long)sBXBlackSrc, BXIDListDump(black));
}

static void BXBLAsk(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sBXDistAsks >= 3 || (now - sBXDistAskAt) < 2.0) return;
    sBXDistAsks++;
    sBXDistAskAt = now;
    BXBLPost(kBXBLReq, @{ @"bundle": BXSelfBundle() });
}

static void BXBLDistRecv(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef userInfo) {
    NSString *nm = (__bridge NSString *)name;
    if (!nm) return;
    NSDictionary *info = (__bridge NSDictionary *)userInfo;
    if ([nm isEqualToString:kBXBLSet]) {
        NSSet *b = BXNormalizedIDSet(info[@"black"]);
        NSSet *w = BXNormalizedIDSet(info[@"white"]);
        if (b.count || w.count) { sBXDistBlack = b; sBXDistWhite = w; }
        BXLog(@"v82: dist recv black=%lu white=%lu",
              (unsigned long)sBXDistBlack.count, (unsigned long)sBXDistWhite.count);
    } else if ([nm isEqualToString:kBXBLReq]) {
        if (sBXDistIsSB) BXBLBroadcast();
    } else if ([nm isEqualToString:kBXBLDiag]) {
        BXLog(@"v82: app diag bundle=%@ blocked=%@ black=%@ white=%@ src=%@ ids=%@",
              info[@"bundle"], info[@"blocked"], info[@"black"], info[@"white"],
              info[@"src"], info[@"ids"]);
    }
}

static void BXBLNotifyWatch(void);

static void BXBLDistBoot(BOOL isSB) {
    if (sBXDistBooted) return;
    sBXDistBooted = YES;
    sBXDistIsSB = isSB;
    CFNotificationCenterRef d = BXBLDistributedCenter();
    if (d) {
        CFNotificationCenterAddObserver(d, NULL, &BXBLDistRecv, (__bridge CFStringRef)kBXBLSet,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(d, NULL, &BXBLDistRecv, (__bridge CFStringRef)kBXBLReq,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    BXBLNotifyWatch();
    if (isSB) {
        BXBLBroadcast();
    } else {
        BXLoadBlockPrefs();
        BXBLAsk();
    }
}

static BOOL BXComputeBlocked(void) {
    NSString *raw = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSString *bid = BXTrimID(raw) ?: @"";
    NSDictionary *prefs = BXLoadBlockPrefs();
    NSMutableArray *black = [NSMutableArray array];
    NSMutableArray *white = [NSMutableArray array];
    if ([prefs[@"UserBlocklist"] isKindOfClass:[NSArray class]])
        [black addObjectsFromArray:prefs[@"UserBlocklist"]];
    if ([prefs[@"UserWhitelist"] isKindOfClass:[NSArray class]])
        [white addObjectsFromArray:prefs[@"UserWhitelist"]];
    /* 偏好一条都没读到（沙箱拦的）就用 SpringBoard 广播来的缓存；缓存也空就再问一次 */
    if (!black.count && !white.count) {
        if (sBXDistBlack.count) [black addObjectsFromArray:[sBXDistBlack allObjects]];
        if (sBXDistWhite.count) [white addObjectsFromArray:[sBXDistWhite allObjects]];
        if (black.count) sBXBlackSrc = 2;
        else BXBLAsk();
    }
    NSSet *blackSet = BXNormalizedIDSet(black);
    NSSet *whiteSet = BXNormalizedIDSet(white);
    sBXWhiteN = whiteSet.count;
    sBXBlackN = blackSet.count;
    sBXBlackIDs = [blackSet allObjects];
    sBXWhiteIDs = [whiteSet allObjects];
    if (bid.length && [whiteSet containsObject:bid]) return NO;
    if (bid.length && [blackSet containsObject:bid]) return YES;
    return BXBundleLooksSystem(raw);
}

static BOOL sBXBlocked = NO;
static CFAbsoluteTime sBXBlockReadAt = 0;

static BOOL BXAppBlocked(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (sBXBlockReadAt == 0 || (now - sBXBlockReadAt) > 1.0) {
        BOOL blocked = BXComputeBlocked();
        if (blocked != sBXBlocked) {
            BXLog(@"v78: blacklist state changed blocked=%d black=%lu white=%lu src=%ld bundle=%@ blackIds=%@ whiteIds=%@",
                  blocked, (unsigned long)sBXBlackN, (unsigned long)sBXWhiteN,
                  (long)sBXBlackSrc, [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                  BXIDListDump(sBXBlackIDs), BXIDListDump(sBXWhiteIDs));
        }
        sBXBlocked = blocked;
        sBXBlockReadAt = now;
    }
    return sBXBlocked;
}

/* v82: 设置里改完黑名单，面板会 post 一条 Darwin 通知（小白条原版也是这么做的）。
 * 每个进程监听一次：SpringBoard 收到就重读偏好并广播，App 收到就作废缓存重新判定。
 * 纯事件驱动，不留定时器。 */
static int sBXBLNotifyToken = 0;

static void BXBLNotifyWatch(void) {
    if (sBXBLNotifyToken) return;
    int rc = notify_register_dispatch(kBXBLChanged.UTF8String, &sBXBLNotifyToken,
                             dispatch_get_main_queue(), ^(int token) {
        sBXBlockReadAt = 0;
        sBXDistAskAt = 0;
        {   /* v69-switch: 作废开关的 cfprefsd 缓存，使关/开即时生效 */
            CFStringRef d = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
            if (d) { CFPreferencesAppSynchronize(d); CFRelease(d); }
        }
        if (sBXDistIsSB) {
            BXBLBroadcast();
        } else {
            BXLoadBlockPrefs();
            if (!sBXBlackN && !sBXWhiteN) BXBLAsk();
        }
        BXLog(@"v82: settings changed notify, re-evaluated blocked=%d black=%lu src=%ld",
              BXAppBlocked(), (unsigned long)sBXBlackN, (long)sBXBlackSrc);
    });
    if (rc != NOTIFY_STATUS_OK) {
        sBXBLNotifyToken = 0;
        BXLog(@"v82: notify watch failed rc=%d", rc);
    }
}

/* v78: Sileo 页面上的横向返回其实来自包里另一份独立 dylib
 * （BXSileoPackageBackFix.dylib），它自己往页面挂手势，不受本文件管。
 * 只挡 Tweak.xm 这条路的话，把 Sileo 加进黑名单它照样会返回，所以在这里给
 * 那个类的 gestureRecognizerShouldBegin: 加一道闸：黑名单命中直接 NO，
 * 取消屏蔽后转调原实现。类不在就什么都不做，非 Sileo 环境零影响。
 *
 * v78 修正两点（现场日志证实「屏蔽了还是能返回」）：
 *   1. 那份 dylib 里有两个手势代理类，BXEdgePanV3Delegate 之前漏拦了，
 *      它同样是横向返回的实现者——现在两个类一起加闸。
 *   2. 本文件先加载、那份 dylib 后加载， ctor 时它的类还不存在，闸等于没装。
 *      所以未装成功时允许重试（创建自己代理类时、扫窗口时各补一次，
 *      装成功就永久停止；没有定时器，不额外耗电）。 */
static BOOL sBXSileoFixGated = NO;

static BOOL sBXSileoShouldBeginGate(id me, SEL sel, UIGestureRecognizer *g, IMP orig) {
    if (BXAppBlocked()) return NO;
    if (orig) return ((BOOL (*)(id, SEL, id))orig)(me, sel, g);
    return YES;
}

/* v82: 两份 dylib 里都有叫 BXEdgePanV3Delegate 的类，objc_getClass 只会返回先注册的
 * 那一个，按名字加闸很可能闸在自己类上，那份 dylib 反而没人管——这就是「黑名单里
 * 屏蔽了还能返回」的直接原因：BXSileoPackageBackFix.dylib 自己完全不看黑名单
 * （它的二进制里连 UserBlocklist 这个字符串都没有），横向返回是它做的。
 * 改成按「实现落在哪个镜像」找闸：只要 gestureRecognizerShouldBegin: /
 * gestureRecognizer:shouldReceiveTouch: 的当前 IMP 来自那份 dylib（它自己的代理类，
 * 或者它替换掉的系统 delegate 实现），一律加闸；未屏蔽时原样转调，行为不变。 */
static IMP sBXGatedIMPs[16];
static int sBXGatedN = 0;

static const char *BXSileoFixImageName(void) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm && strstr(nm, "BXSileoPackageBackFix.dylib")) return nm;
    }
    return NULL;
}

static BOOL BXImpFromSileoFix(IMP imp) {
    if (!imp) return NO;
    Dl_info info;
    if (!dladdr((void *)imp, &info) || !info.dli_fname) return NO;
    return strstr(info.dli_fname, "BXSileoPackageBackFix.dylib") != NULL;
}

static BOOL BXGateMethod(Class cls, SEL sel, BOOL twoArg) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (!BXImpFromSileoFix(orig)) return NO;
    for (int i = 0; i < sBXGatedN; i++) if (sBXGatedIMPs[i] == orig) return NO;
    if (sBXGatedN >= (int)(sizeof(sBXGatedIMPs) / sizeof(sBXGatedIMPs[0]))) return NO;
    IMP gate;
    if (!twoArg) {
        gate = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            return sBXSileoShouldBeginGate(me, sel, g, orig);
        });
    } else {
        gate = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UITouch *touch) {
            if (BXAppBlocked()) return NO;
            return ((BOOL (*)(id, SEL, id, id))orig)(me, sel, g, touch);
        });
    }
    method_setImplementation(m, gate);
    sBXGatedIMPs[sBXGatedN++] = orig;
    BXLog(@"v82: gated %s on %s", sel_getName(sel), class_getName(cls));
    return YES;
}

static int BXGateOneSileoClass(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) return 0;
    int n = 0;
    if (BXGateMethod(cls, @selector(gestureRecognizerShouldBegin:), NO)) n++;
    if (BXGateMethod(cls, @selector(gestureRecognizer:shouldReceiveTouch:), YES)) n++;
    return n;
}

static int BXGateSileoClassesInImage(void) {
    if (!BXSileoFixImageName()) return 0;   /* 那份 dylib 没进本进程，什么都不做 */
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    if (!list) return 0;
    int gated = 0;
    SEL sels[2] = { @selector(gestureRecognizerShouldBegin:),
                    @selector(gestureRecognizer:shouldReceiveTouch:) };
    for (unsigned int i = 0; i < count; i++) {
        for (int s = 0; s < 2; s++) {
            if (BXGateMethod(list[i], sels[s], s == 1)) gated++;
        }
    }
    free(list);
    BXLog(@"v82: sileo fix scan classes=%u gated=%d", count, gated);
    return gated;
}

/* v82: 那份 dylib 真正的返回动作是它自己 hook -[UIWindow sendEvent:] 之后调
 * -[UINavigationController popViewControllerAnimated:]（二进制里就有这个 selector），
 * 光拦手势代理拦不住。这里给 pop 加一道「调用方是谁」的闸：本进程命中黑名单、
 * 且这次 pop 是从 BXSileoPackageBackFix.dylib 里发出来的，直接吞掉；
 * App 自己的返回按钮、系统侧滑都不受影响。 */
static BOOL sBXNavPopGated = NO;

static BOOL BXCallerFromSileoFix(void *ret) {
    if (!ret) return NO;
    Dl_info info;
    if (!dladdr(ret, &info) || !info.dli_fname) return NO;
    return strstr(info.dli_fname, "BXSileoPackageBackFix.dylib") != NULL;
}

static int BXGateSileoPop(void) {
    if (sBXNavPopGated) return 1;
    SEL sel = @selector(popViewControllerAnimated:);
    Method m = class_getInstanceMethod([UINavigationController class], sel);
    if (!m) return 0;
    IMP orig = method_getImplementation(m);
    IMP gate = imp_implementationWithBlock(^UIViewController *(id me, BOOL animated) {
        if (BXAppBlocked() && BXCallerFromSileoFix(__builtin_return_address(0))) {
            BXLog(@"v82: veto pop from sileo fix in blocked app");
            return nil;
        }
        return ((UIViewController *(*)(id, SEL, BOOL))orig)(me, sel, animated);
    });
    method_setImplementation(m, gate);
    sBXNavPopGated = YES;
    BXLog(@"v82: popViewControllerAnimated gate installed");
    return 1;
}

static void BXGateSileoFix(void) {
    if (sBXSileoFixGated) return;
    int n = BXGateSileoClassesInImage();
    if (n == 0) {
        n = BXGateOneSileoClass("BXSileoPackageBackDelegate") +
            BXGateOneSileoClass("BXEdgePanV3Delegate");
    }
    if (BXGateSileoPop()) n++;
    if (n == 0) return;
    sBXSileoFixGated = YES;
    BXLog(@"v78: sileo fix gate installed gated=%d blocked=%d", n, sBXBlocked);
}

/* v87: 自检面板 bundle 里那份页面可执行文件 BXBLPage：装到哪了、多大、dlopen 成不成功。
 * 0.4.16.27 起黑名单页不再是独立偏好 bundle（面板里用 bundle= 跳外部 bundle 在你机器上
 * 报 error loading the preference bundle），而是 Bottom-xPrefs.bundle 自己的可执行文件，
 * 入口只写 detail=类名，和小白条原版那四个子页同一个路子。只在 ctor 跑一次，
 * 两次 stat 加一次可选 dlopen，不留定时器。非设置进程只查文件，不加载。 */
static void BXProbeBLBundle(void) {
    static BOOL sBXBLProbed = NO;
    if (sBXBLProbed) return;
    sBXBLProbed = YES;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL hostPrefs = objc_getClass("PSListController") != Nil;
    NSArray *dirs = @[ @"/Library/PreferenceBundles/Bottom-xPrefs.bundle",
                       @"/var/jb/Library/PreferenceBundles/Bottom-xPrefs.bundle" ];
    for (NSString *dir in dirs) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:dir isDirectory:&isDir]) {
            BXLog(@"v87: panel probe %@ missing", dir);
            continue;
        }
        NSString *exe = [dir stringByAppendingString:@"/BXBLPage"];
        NSString *orig = [dir stringByAppendingString:@"/Bottom-xPrefs"];
        NSDictionary *ea = [fm attributesOfItemAtPath:exe error:nil];
        NSDictionary *oa = [fm attributesOfItemAtPath:orig error:nil];
        BXLog(@"v87: panel probe %@ isdir=%d page=%@ mode=%@ orig=%@ host=%d", dir, isDir,
              ea[NSFileSize] ?: @"-", ea[NSFilePosixPermissions] ?: @"missing",
              oa[NSFileSize] ?: @"-", hostPrefs);
        if (!hostPrefs || !ea) continue;
        void *handle = dlopen([exe UTF8String], RTLD_NOW);
        const char *err = handle ? "" : (dlerror() ?: "unknown");
        BXLog(@"v87: panel dlopen ok=%d cls=%d err=%s", handle != NULL,
              objc_getClass("BXBLListController") != Nil, err);
    }
}

/* The master "启用 全局返回" switch was removed from the panel (v70). The
 * tweak is now always on; the two gesture sub-switches still work as before.
 * v77: "always on" now means "on outside the blacklist". */
static BOOL BXMasterEnabled(void) {
    return !BXAppBlocked();
}

static BOOL BXEdgeEnabled(void) {
    return BXMasterEnabled() && BXSwitchBool(@"EdgeSwipeBackEnabled", YES);
}

static BOOL BXGlobalEnabled(void) {
    return BXMasterEnabled() && BXSwitchBool(@"GlobalSwipeBackEnabled", YES);
}

/* ---------------- helpers ---------------- */

static UIWindow *BXKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;
    for (UIWindow *w in [app windows]) {
        if (w && !w.hidden && w.isKeyWindow) return w;
    }
    return [app keyWindow];
}

static UINavigationController *BXFindNav(id vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)vc;
        if (nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [(UIViewController *)vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(childViewControllers)]) {
        for (UIViewController *child in [(UIViewController *)vc childViewControllers]) {
            UINavigationController *nav = BXFindNav(child, depth + 1);
            if (nav) return nav;
        }
    }
    return nil;
}

/* Descend to the VC actually on screen, through BOTH navigation stacks and
 * presented VCs. The old version only followed presentedViewController, so in
 * Settings it stopped at the OUTER UINavigationController (whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController]) and BXFindNav popped that
 * outer stack - removing the whole inner PSUIPrefsRootController at once. That
 * is the "returns two levels" the field log showed: stack=3 inner nav vanished
 * and the outer nav dropped 2 -> 1 in a single swipe. */
static id BXTopViewController(void) {
    UIWindow *window = BXKeyWindow();
    id vc = [window rootViewController];
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        id next = nil;
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UINavigationController *nav = (UINavigationController *)vc;
            next = [nav visibleViewController];
            if (!next) next = [nav topViewController];
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            next = [(UITabBarController *)vc selectedViewController];
        }
        if (!next && [vc respondsToSelector:@selector(presentedViewController)]) {
            next = [(UIViewController *)vc presentedViewController];
        }
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

static BOOL BXWKWebGoBack(UIView *view, NSInteger depth) {
    if (!view || depth > 12) return NO;
    /* v62: resolve WKWebView lazily so no WebKit symbols are linked in. */
    Class wkCls = objc_getClass("WKWebView");
    if (wkCls && [view isKindOfClass:wkCls]) {
        SEL canSel = NSSelectorFromString(@"canGoBack");
        SEL goSel  = NSSelectorFromString(@"goBack");
        BOOL (*canIMP)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if ([view respondsToSelector:canSel] && canIMP(view, canSel)) {
            if ([view respondsToSelector:goSel]) {
                ((void (*)(id, SEL))objc_msgSend)(view, goSel);
            }
            return YES;
        }
    }
    for (UIView *sub in [view subviews]) {
        if (BXWKWebGoBack(sub, depth + 1)) return YES;
    }
    return NO;
}

/* v18: UIKit's animated pop keeps the navigation view interaction-disabled for
 * its whole ~0.35s transition. In the v16 log the second swipe was never
 * rejected by our cooldown or transition guard - it simply arrived about a
 * second later, because the first page was still animating and ignoring touch.
 * Change the stack immediately and paint a short layer animation instead: a
 * CoreAnimation transition does not block the next gesture, so consecutive
 * backs stay usable while the previous page is still visually settling.
 * v18: use a cheap cross-fade instead of a full-layer push; the push snapshot
 * looked choppy when the device was forced to 120Hz. */
static void BXQuickBackAnimation(UIView *view, NSString *type, NSString *subtype) {
    BXEnsureSliderPrefs();
    NSTimeInterval duration = kBXPopDuration / sBXAnimScale;
    BXLog(@"v72: back anim duration=%.3f animScale=%.2f", duration, sBXAnimScale);

    /* v73: 统一成「整窗快照淡出」。原先给 nav.view / 呈现容器加 CATransition，时长
     * 一样，但各层级被动画的图层不同，App 自己的布局动画会顶掉或提前结束它，看起来
     * 就快慢不一。快照盖在窗口最上层按固定时长淡出，任何层级都一致；
     * userInteractionEnabled=NO 让触摸穿透，不挡下一次返回手势。 */
    UIWindow *window = BXKeyWindow() ?: view.window;
    UIView *snap = window ? [window snapshotViewAfterScreenUpdates:NO] : nil;
    if (snap) {
        snap.frame = window.bounds;
        snap.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        snap.userInteractionEnabled = NO;
        [window addSubview:snap];
        [UIView animateWithDuration:duration
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ snap.alpha = 0.0; }
                         completion:^(BOOL finished) { [snap removeFromSuperview]; }];
        return;
    }

    if (!view || !view.layer) return;
    CATransition *tr = [CATransition animation];
    tr.type = type;
    tr.subtype = subtype;
    tr.duration = duration;
    tr.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    tr.removedOnCompletion = YES;
    [view.layer addAnimation:tr forKey:@"bxQuickBack"];
}

/* Find the deepest UIScrollView under a point (window coordinates). We record
 * it at gesture-begin and later compare its contentOffset: if the list really
 * scrolled, this pan was a scroll, not a back swipe. This kills the "slight
 * diagonal while scrolling fires global back" problem without making the
 * swipe itself longer or harder to trigger. */
static UIScrollView *BXScrollViewUnderPoint(UIView *root, CGPoint pInWindow,
                                            UIView *refWindow, NSInteger depth) {
    if (!root || depth > 24) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    UIScrollView *deepest = [root isKindOfClass:[UIScrollView class]] ? (UIScrollView *)root : nil;
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIScrollView *found = BXScrollViewUnderPoint(sub, pInWindow, refWindow, depth + 1);
        if (found) return found;
    }
    return deepest;
}

/*
 * Did the system's own interactive-pop (or any other transition) already start
 * moving the page? The global swipe is left->right, the same direction as
 * UINavigationController's interactivePopGestureRecognizer, so one physical
 * swipe can be consumed by BOTH. When that happens the system pops one level
 * and BXPerformBack pops another -> two levels at once. Bail out completely
 * while a transition is in flight so one swipe always equals one level.
 */
static BOOL BXTransitionInFlight(void) {
    id top = BXTopViewController();
    if (!top) return NO;

    /* v16: the ONLY transition we must genuinely yield to is the SYSTEM's
     * interactive pop gesture being actively dragged by the user's finger.
     * That is what can pop a level on its own and double-pop with ours.
     *
     * v15 wrongly treated any non-nil transitionCoordinator as a blocker and
     * used a 0.35s "our own pop" time window. When a page's transition ran a
     * little longer, the follow-up swipe landed just outside that window, got
     * classified as "transition in flight" and was silently dropped -> the
     * user had to swipe again, which felt like a pause only between the 1st
     * and 2nd back. Checking the gesture's live state has no timing window at
     * all, so our own fast pop can never block the next back. */
    UINavigationController *nav = BXFindNav(top, 0);
    if (!nav && [top isKindOfClass:[UIViewController class]]) {
        UIViewController *uivc = (UIViewController *)top;
        if ([uivc respondsToSelector:@selector(navigationController)]) {
            UINavigationController *nc = [uivc navigationController];
            if ([nc isKindOfClass:[UINavigationController class]]) nav = nc;
        }
    }
    if (nav) {
        @try {
            UIGestureRecognizer *ipg = [nav interactivePopGestureRecognizer];
            if (ipg && (ipg.state == UIGestureRecognizerStateBegan ||
                        ipg.state == UIGestureRecognizerStateChanged)) {
                return YES;  /* system pop actively tracking a finger: yield */
            }
        } @catch (NSException *e) {
            /* ignore */
        }
    }

    /* A covering VC being dismissed by something else (not our pop) still
     * warrants a yield. Ignore dismissals we just caused ourselves. */
    CFAbsoluteTime ourPopAge = CFAbsoluteTimeGetCurrent() - sOurPopAt;
    BOOL ourOwnTransition = (sOurPopAt > 0 && ourPopAge >= 0 && ourPopAge < 0.8);
    id vc = top;
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        if ([vc isKindOfClass:[UIViewController class]]) {
            UIViewController *uivc = (UIViewController *)vc;
            if ([uivc isBeingDismissed] && !ourOwnTransition) return YES;
        }
        if (![vc respondsToSelector:@selector(presentingViewController)]) break;
        id p = [(UIViewController *)vc presentingViewController];
        if (!p) break;
        vc = p;
    }
    return NO;
}

/* NOTE: we deliberately do NOT disable the system's interactivePopGestureRecognizer.
 * The field log proved the "two levels" came from popping the OUTER nav (fixed
 * by descending to the visible leaf in BXTopViewController / BXFindNav), not
 * from the system gesture stacking. Leaving it enabled keeps native swipes
 * working in every app. One physical swipe is still guaranteed to be one level
 * by BXTransitionInFlight() (bail while iOS is already transitioning) and by
 * the mutual-exclusion delegate below. */

/* ---------------- locate the nav that actually owns the visible page ---------------- */
/*
 * The v10 approach (descend from window.rootViewController) was unreliable:
 * Settings has an OUTER UINavigationController whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController], and PSUIPrefsRootController
 * is ITSELF a UINavigationController (stack 2-3). Whichever one BXTopViewController
 * stopped at decided which stack got popped, so the same swipe sometimes popped
 * the inner stack (correct, one level) and sometimes the outer stack (removed the
 * whole inner nav = "three levels at once").
 *
 * v11 fixes this by starting from the finger: hit-test the touch point, walk the
 * responder chain up to the UIViewController actually under the finger, then pick
 * the INNERMOST navigation controller whose stack contains that VC. That nav is
 * unambiguously the one showing the page the user is looking at, so popping it is
 * always exactly one level.
 */
static UIViewController *BXViewControllerAtPoint(UIView *root, CGPoint pInWindow,
                                                 UIView *refWindow) {
    if (!root || !refWindow) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    /* deepest subview first */
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIViewController *vc = BXViewControllerAtPoint(sub, pInWindow, refWindow);
        if (vc) return vc;
    }
    /* this view's own next responder may be a view controller */
    UIResponder *r = [root nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

static void BXCollectNavs(id vc, NSMutableArray *out, NSInteger depth) {
    if (!vc || depth > 24) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        if (![out containsObject:vc]) [out addObject:vc];
    }
    if (![vc isKindOfClass:[UIViewController class]]) return;
    UIViewController *uivc = (UIViewController *)vc;
    for (UIViewController *child in [uivc childViewControllers]) {
        BXCollectNavs(child, out, depth + 1);
    }
    id presented = [uivc presentedViewController];
    if (presented) BXCollectNavs(presented, out, depth + 1);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *stackVC in [(UINavigationController *)vc viewControllers]) {
            BXCollectNavs(stackVC, out, depth + 1);
        }
    }
}

/* Pick the nav that DIRECTLY owns the finger's VC. "Innermost" must NOT be
 * guessed from stack depth: in Settings the outer nav has stack=2 while the
 * inner PSUIPrefsRootController has stack=3, so "smallest stack" picks the
 * wrong (outer) one. The correct nav is simply vc.navigationController - the
 * controller that pushed the very page under the finger. */
static UINavigationController *BXNavForViewController(UIViewController *vc) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) return nil;

    /* 1) the VC's own navigation controller is unambiguously the owner */
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXLog(@"nav-for-vc owner: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
    }

    /* 2) the VC may itself be a nav (e.g. finger landed on an embedded nav) */
    if ([vc isKindOfClass:[UINavigationController class]] &&
        [(UINavigationController *)vc viewControllers].count > 1) {
        BXLog(@"nav-for-vc self: %@ stack=%lu", NSStringFromClass([vc class]),
              (unsigned long)[(UINavigationController *)vc viewControllers].count);
        return (UINavigationController *)vc;
    }

    /* 3) walk parents up: first ancestor with a poppable nav wins */
    UIViewController *cur = [vc parentViewController];
    NSInteger guard = 0;
    while (cur && guard++ < 32) {
        UINavigationController *nav = [cur navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXLog(@"nav-for-vc parent: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
        if ([cur isKindOfClass:[UINavigationController class]] &&
            [(UINavigationController *)cur viewControllers].count > 1) {
            BXLog(@"nav-for-vc parentNav: %@ stack=%lu vc=%@", NSStringFromClass([cur class]),
                  (unsigned long)[(UINavigationController *)cur viewControllers].count,
                  NSStringFromClass([vc class]));
            return (UINavigationController *)cur;
        }
        cur = [cur parentViewController];
    }

    /* 4) last resort: collect all navs and take the deepest poppable one */
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *navs = [NSMutableArray array];
    for (UIWindow *w in [app windows]) BXCollectNavs([w rootViewController], navs, 0);
    UINavigationController *best = nil;
    for (UINavigationController *nav in navs) {
        if (nav.viewControllers.count > 1 &&
            (!best || nav.viewControllers.count > best.viewControllers.count)) best = nav;
    }
    if (best) BXLog(@"nav-for-vc fallback: %@ stack=%lu vc=%@", NSStringFromClass([best class]),
                    (unsigned long)[best viewControllers].count, NSStringFromClass([vc class]));
    return best;
}

/*
 * The stock UINavigationController back gesture is a
 * UIScreenEdgePanGestureRecognizer exposed as interactivePopGestureRecognizer.
 * If it and our pan both consume one physical swipe, iOS pops one level and BX
 * pops another -> the "returns two levels" seen in Settings. Recognize these
 * as the one system gesture that must never run together with ours.
 */
static BOOL BXIsSystemBackGesture(UIGestureRecognizer *other) {
    if (!other) return NO;
    if ([other isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) return YES;
    @try {
        id top = BXTopViewController();
        UINavigationController *nav = BXFindNav(top, 0);
        if (nav && other == [nav interactivePopGestureRecognizer]) return YES;
    } @catch (NSException *e) {
        /* ignore */
    }
    return NO;
}

/* v31: In the Messages list, a left-to-right swipe on a single message cell is
 * interpreted by MobileSMS as its own "pin" (置顶) action. Since our global
 * back is also left-to-right, both fire together -> a back swipe pins a message.
 * Exactly like v21 (field-proven), when running inside Messages we stay
 * simultaneous with the cell recognizer but disable it for a short moment so
 * only our back swipe acts. Scoped by bundle id: no effect in other apps.
 * Restored verbatim from v21/v27 which the user had validated on device. */
static BOOL BXIsMessagesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"com.apple.MobileSMS"] ||
              [bid isEqualToString:@"com.apple.mobilesms"];
    });
    return yes;
}

/* v42 - Bilibili's vertical player ships a plain UIPanGestureRecognizer on a
 * UIView (NOT UIScreenEdgePanGestureRecognizer, NOT the stock interactivePop).
 * swipeback field log (BXEdgeSwipeBack.log, tv.danmaku.bilianime) proved that
 * every rightward back swipe was swallowed here: BXAppNativeBackPanActive
 * mistook that player pan for an "app native back" and we yielded, so the
 * back never fired. Bilibili itself does NOT support middle-of-video right
 * swipe to go back - the pan is a player gesture, not a back. Scope the fix
 * strictly by bundle id: only Bilibili stops yielding; every other app keeps
 * the v19/Xiaohongshu anti-double-pop behaviour byte-for-byte. */
static BOOL BXIsBilibiliApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"tv.danmaku.bilianime"] ||
              [bid isEqualToString:@"tv.danmaku.bili"];
    });
    return yes;
}

/* v58 - only the LEAF VC decides whether the finger is on the comment/intro
 * sheet. Never walk the parent chain: the video page STPlayerController has
 * STListVC as an ancestor, so parent matching would kill video-page back
 * (v46 lesson). Matching the exact class of the VC under the finger keeps
 * the video page (STPlayerController) on the normal v42 global back path. */
static BOOL BXIsBiliSheetLeaf(id hitVC, NSString **outLeaf) {
    NSString *leaf = hitVC ? NSStringFromClass([hitVC class]) : @"";
    if (outLeaf) *outLeaf = leaf;
    return [leaf isEqualToString:@"Story.STListVC"] ||
           [leaf isEqualToString:@"STListVC"] ||
           [leaf isEqualToString:@"Story.STIntroVC"] ||
           [leaf isEqualToString:@"STIntroVC"];
}

/* v58 - diagnostic only: tag the system Files app so we can log exactly
 * where its gesture dies. No behaviour change for Files in this build. */
static BOOL BXIsFilesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        yes = [bid isEqualToString:@"com.apple.DocumentsApp"] ||
              [bid isEqualToString:@"com.apple.files"] ||
              [bid hasPrefix:@"com.apple.DocumentsApp"];
    });
    return yes;
}

/* ============================================================================
 * v60 - PanCake-style native navigation back, FILES APP ONLY.
 *
 * The exact hook PanCake uses to make the system Files app return is:
 *   UINavigationController :: _layoutTopViewController
 * and the pan is attached to the CURRENT TOP VIEW CONTROLLER'S VIEW
 * (topViewController.view), NOT to nav.view. Its target is the stock
 * interactivePopGestureRecognizer.delegate (PanCake's _cachedInteractionController)
 * and the action is the private handleNavigationTransition:. That drives UIKit's
 * OWN interactive pop.
 *
 * v59 hooked viewDidAppear: and put the pan on nav.view. In Files that never
 * eats the touch (the top VC's view is above it) and a nav controller's
 * viewDidAppear: fires at most once - hence no log and no return at all.
 *
 * Scoped strictly to BXIsFilesApp(); the v42 path, thresholds, feel and the
 * stock side swipe in every other app are untouched:
 *  - the stock interactivePopGestureRecognizer is NOT disabled;
 *  - our new pan yields the left edge band and any in-flight stock pop, so
 *    native side swipe is preserved;
 *  - once installed, our window pan yields in Files to avoid a double pop.
 * ==========================================================================*/
static IMP sBXNavLayoutTopIMP = NULL;
static SEL  sBXNavLayoutTopSEL = NULL;

static BOOL BXFilesPanIsLeftToRight(UIPanGestureRecognizer *g) {
    CGPoint v = [g velocityInView:[g view]];
    if (fabs(v.x) <= fabs(v.y)) return NO;   /* horizontal dominant only */
    return v.x > 0;                          /* left -> right */
}

static Class BXFilesNativePanDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXFilesNativePanDelegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                UINavigationController *nav = objc_getAssociatedObject(g, &kBXFilesNavRefKey);
                if (!nav || [[nav viewControllers] count] < 2) return NO;
                /* Left edge belongs to the stock interactivePopGestureRecognizer:
                 * leave the native side swipe fully intact. */
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:[g view]];
                if (p.x < kBXEdgeBand) return NO;
                if (!BXFilesPanIsLeftToRight((UIPanGestureRecognizer *)g)) return NO;
                UIGestureRecognizer *ipg = nil;
                @try { ipg = [nav interactivePopGestureRecognizer]; } @catch (NSException *e) { }
                if (ipg && ([ipg state] == UIGestureRecognizerStateBegan ||
                            [ipg state] == UIGestureRecognizerStateChanged)) return NO;
                BXLog(@"v60: files native pan shouldBegin YES");
                return YES;
            } @catch (NSException *e) { return NO; }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g,
                                                       UIGestureRecognizer *o) {
            return YES;   /* coexist with list scroll pans */
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");
        objc_registerClassPair(cls);
    });
    return cls;
}

static void BXInstallFilesNativePanOnTopVC(UINavigationController *nav) {
    if (!BXIsFilesApp()) return;
    if (BXAppBlocked()) return;   /* v77: 黑名单里的 App 连原生返回也不装 */
    if (![nav isKindOfClass:[UINavigationController class]]) return;
    UIViewController *top = nil;
    @try { top = [nav topViewController]; } @catch (NSException *e) { return; }
    if (!top || ![top isViewLoaded]) return;
    NSArray *stack = nil;
    @try { stack = [nav viewControllers]; } @catch (NSException *e) { return; }
    if (stack.count == 0 || top == [stack objectAtIndex:0]) return;  /* root: nothing to pop */
    UIView *v = [top view];
    if (!v) return;
    if (objc_getAssociatedObject(v, &kBXFilesNativePanKey)) return;  /* once per top view */

    id target = nil;
    SEL action = NSSelectorFromString(@"handleNavigationTransition:");
    @try { target = [[nav interactivePopGestureRecognizer] delegate]; }
    @catch (NSException *e) { target = nil; }
    if (!target || ![target respondsToSelector:action]) {
        @try { target = [nav valueForKey:@"_cachedInteractionController"]; }
        @catch (NSException *e) { target = nil; }
    }
    if (!target || ![target respondsToSelector:action]) {
        BXLog(@"v60: files native pop target unavailable - keep window pan");
        return;
    }

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:target
                                                                          action:action];
    [pan setDelegate:(id)BXFilesNativePanDelegateClass()];
    objc_setAssociatedObject(pan, &kBXFilesNavRefKey, nav, OBJC_ASSOCIATION_ASSIGN);
    [v addGestureRecognizer:pan];
    objc_setAssociatedObject(v, &kBXFilesNativePanKey, pan,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    sBXFilesNativePanInstalled = YES;
    BXLog(@"v60: files native pan installed on %@ target=%@",
          NSStringFromClass([top class]), NSStringFromClass([target class]));
}

static void BXFilesSwizzleNav(void) {
    Class cls = [UINavigationController class];
    SEL sel = NSSelectorFromString(@"_layoutTopViewController");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        BXLog(@"v60: _layoutTopViewController not found - keep window pan");
        return;
    }
    sBXNavLayoutTopSEL = sel;
    sBXNavLayoutTopIMP = method_getImplementation(m);
    IMP newIMP = imp_implementationWithBlock(^(UINavigationController *me) {
        if (sBXNavLayoutTopIMP)
            ((void (*)(id, SEL))sBXNavLayoutTopIMP)(me, sBXNavLayoutTopSEL);
        BXInstallFilesNativePanOnTopVC(me);
    });
    method_setImplementation(m, newIMP);
    BXLog(@"v60: swizzled UINavigationController _layoutTopViewController");
}

/*
 * v19: apps such as Xiaohongshu ship their OWN full-screen global back pan
 * (not the stock UIScreenEdgePanGestureRecognizer). Our global pan lives on
 * the window and recognizes on the same touch, so the app pops one level and
 * we pop another -> the two gestures fight and pages jump two levels / feel
 * stuck. When such an app gesture is active along the finger's responder
 * chain, yield to it: the app performs its native back and we do nothing.
 * Direction check keeps ordinary horizontal drags/tab pans from triggering a
 * false yield.
 */
static CFAbsoluteTime sAppNativePanAt = 0;

static BOOL BXAppNativeBackPanActive(UIPanGestureRecognizer *ours, UIView *view) {
    /* v20/v27: in Messages the cell's rightward swipe is "pin/edit", not a
     * back. Never mistake it for an app-native back or we yield and lose the
     * swipe entirely. Our back wins there instead (see delegate below).
     * v31 omitted this line -> Messages global back broke; restored in v32. */
    if (BXIsMessagesApp()) return NO;

    /* v58 - diagnostic: log whether a Files-app pan would be (mis)taken for
     * an app-native back. Behaviour unchanged (still yields) so this version
     * only observes; the log tells us whether the yield is what kills Files. */
    if (BXIsFilesApp()) BXLog(@"v58: files entering app-native-back-yield probe");

    /* v42 - Bilibili's player pan is not a back gesture: never yield to it,
     * otherwise the global right-swipe back is swallowed on the video page
     * (field-confirmed in BXEdgeSwipeBack.log). Scoped to Bilibili only. */
    if (BXIsBilibiliApp()) {
        BXLog(@"v42: bilibili - skip app-native-back yield");
        return NO;
    }

    UIView *v = view;
    int depth = 0;
    while (v && depth++ < 24) {
        NSArray *gs = [v gestureRecognizers] ?: @[];
        for (UIGestureRecognizer *g in gs) {
            if (g == ours) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;   /* one of ours on the window */
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            /* v39: skip ONLY the real stock interactivePopGestureRecognizer.
             * Previously BXIsSystemBackGesture() also skipped an app's own
             * UIScreenEdgePanGestureRecognizer (Bilibili player). Now that
             * simIMP coexists with such pans, we must still yield when that
             * app pan is actively dragging a back - otherwise two back steps.
             * An edge pan merely existing (not dragging) won't pass the
             * state + translation check below, so no false yield. */
            BOOL realStockPop = NO;
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) realStockPop = YES;
            } @catch (NSException *e) { /* ignore */ }
            if (realStockPop) continue;                              /* stock pop handled elsewhere */
            UIGestureRecognizerState s = [g state];
            if (s != UIGestureRecognizerStateBegan && s != UIGestureRecognizerStateChanged) continue;
            if ([v isKindOfClass:[UIScrollView class]] &&
                g == [(UIScrollView *)v panGestureRecognizer]) continue;  /* list scroll */
            UIPanGestureRecognizer *pg = (UIPanGestureRecognizer *)g;
            CGPoint tr = [pg translationInView:v];
            if (tr.x > 10.0 && tr.x >= fabs(tr.y) * 0.8) {
                BXLog(@"yield: app native back pan %@ state=%ld tx=%.1f on %@",
                      NSStringFromClass([g class]), (long)s, tr.x, NSStringFromClass([v class]));
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

static UIView *BXHitViewAtPoint(UIView *root, CGPoint pInRoot) {
    if (!root) return nil;
    @try {
        return [root hitTest:pInRoot withEvent:nil];
    } @catch (NSException *e) {
        return nil;
    }
}

/* v64: photo viewer (Weibo / Photos image zoom). Detect an image pager by its
 * two unambiguous shape signatures along the hit-view chain: a wide paging
 * scroll view, or a zoomed scroll view. A mere pinch recognizer is deliberately
 * NOT enough (maps / WKWebView also pinch -> would break WeChat/QQ). */
static BOOL BXInPhotoViewerAtPoint(UIView *root, CGPoint pInRoot) {
    UIView *v = BXHitViewAtPoint(root, pInRoot);
    NSInteger guard = 0;
    while (v && guard++ < 24) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            BOOL pagingWide = [sv isPagingEnabled] &&
                              sv.contentSize.width > CGRectGetWidth(sv.bounds) * 1.2;
            CGFloat zoom = 1.0;
            if ([sv respondsToSelector:@selector(zoomScale)]) zoom = [sv zoomScale];
            if (pagingWide || zoom > 1.01) {
                BXLog(@"v64: photo-viewer scroll %@ paging=%d zoom=%.2f",
                      NSStringFromClass([v class]), pagingWide, zoom);
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

/* v40: convert a point from a view's own coordinates into SCREEN physical
 * coordinates. A full-screen video player can put its pan host view / window
 * under a non-identity transform (mirror/rotate); translationInView: then
 * reports directions in that transformed space, so a real left-to-right swipe
 * shows up as tx<0 and global back is rejected (field log 34: start x=291,
 * tx=-221 on the video page while the same gesture worked on plain pages).
 * Screen coordinates are transform-independent. On an ordinary page the
 * window transform is identity, so screen delta == translationInView exactly
 * and the original v19 feel is unchanged. */
static CGPoint BXScreenPoint(UIView *view, CGPoint pInView) {
    if (!view) return pInView;
    @try {
        if ([view respondsToSelector:@selector(convertPoint:toCoordinateSpace:)]) {
            return [view convertPoint:pInView
                    toCoordinateSpace:[[UIScreen mainScreen] coordinateSpace]];
        }
    } @catch (NSException *e) { /* fall through */ }
    return pInView;
}

/* v30: keyboard yield that covers BOTH the system keyboard window and
 * third-party IME keys (WeChat Input delete-key slide-up), without the v28
 * over-broad substring scan that killed Bilibili global back.
 *
 * v29 used NSClassFromString(@"UITextEffectsWindow") + isKindOfClass, but that
 * private class often resolves to nil inside the host app process, so the
 * check never fired (field log: zero "skip keyboard" lines). Compare the
 * object's actual class name instead - reliable for private classes.
 *
 * No substring matching, no UITextField/UITextView check (those are ordinary
 * inputs - matching them is exactly what broke Bilibili). */
static BOOL BXIsKeyboardWindow(UIView *v) {
    UIWindow *w = nil;
    if ([v isKindOfClass:[UIWindow class]]) {
        w = (UIWindow *)v;
    } else {
        w = [v window];
    }
    if (!w) return NO;
    NSString *wn = NSStringFromClass([w class]);
    return [wn isEqualToString:@"UITextEffectsWindow"] ||
           [wn isEqualToString:@"UIRemoteKeyboardWindow"] ||
           [wn isEqualToString:@"UIKeyboardWindow"];
}

static BOOL BXIsKeyboardInputChain(UIView *v) {
    if (!v) return NO;
    /* 1) keyboard / remote-keyboard window (exact class name of the object) */
    if (BXIsKeyboardWindow(v)) return YES;
    /* 2) third-party IME keys live inside UIInputView subclasses. Class
     *    hierarchy check on the touch view, only 6 levels up - never a
     *    substring scan, never a plain text field/text view. */
    Class inputViewClass = [UIInputView class];
    int depth = 0;
    for (UIView *x = v; x && depth++ < 6; x = [x superview]) {
        if (inputViewClass && [x isKindOfClass:inputViewClass]) return YES;
    }
    return NO;
}

/*
 * One gesture = exactly one level back, matching a real home-indicator tap:
 *   pop one nav level -> dismiss one presented VC -> webview back one page
 *   -> already at root: go home.
 * No delayed "did the page move?" probe: that probe mis-reads the in-flight
 * pop animation and fires a second back, which is what skipped levels.
 */
static void BXPerformBack(BOOL isGlobal) {
    /* v78: 每次返回都带上进程身份 + 当前黑名单判定，用来区分「我们做的返回」
     * 和「别的 dylib / 系统自带侧滑」——日志里没有这一行却仍然能返回，就说明
     * 那个 App 里的返回手势根本不是本插件提供的。 */
    BXLog(@"v78: back request global=%d bundle=%@ blocked=%d black=%lu ids=%@",
          isGlobal, [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
          BXAppBlocked(), (unsigned long)sBXBlackN, BXIDListDump(sBXBlackIDs));
    /* v82: 沙箱 App 写不进日志文件，这里把第一次判定的原始数据用分布式通知丢给
     * SpringBoard 代写，这样「屏蔽了还能返回」到底是被哪条路返回的、黑名单读到了
     * 几个，能直接从同一份日志里看到。每个进程只发一次。 */
    static BOOL sBXDiagSent = NO;
    if (!sBXDiagSent) {
        sBXDiagSent = YES;
        BXBLPost(kBXBLDiag, @{ @"bundle": BXSelfBundle(),
                               @"blocked": @(sBXBlocked ? 1 : 0),
                               @"black": @(sBXBlackN), @"white": @(sBXWhiteN),
                               @"src": @(sBXBlackSrc), @"ids": BXIDListDump(sBXBlackIDs) });
    }
    /* v78: 最后一道闸——黑名单命中时任何路径都不执行返回。 */
    if (BXAppBlocked()) {
        BXLog(@"v78: back skipped, app in blacklist bundle=%@",
              [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
        return;
    }
    if (BXTransitionInFlight()) {
        BXLog(@"back: skip, system transition already in flight");
        return;
    }

    /* NOTE: the system interactive pop is now suppressed in
     * gestureRecognizerShouldBegin: (as soon as our global pan starts), not
     * here. Suppressing it after the gesture ended was too late: the system
     * had already claimed the swipe and popped its own level. */

    UIWindow *window = BXKeyWindow();

    /* Which page was under the finger when the gesture began? */
    id hitVC = objc_getAssociatedObject(sCurrentPan, &kBXHitVCKey);
    if (!hitVC || [hitVC isKindOfClass:[NSNull class]]) hitVC = BXTopViewController();

    UINavigationController *nav = BXNavForViewController(hitVC);
    if (BXIsFilesApp()) {
        BXLog(@"v58: files back global=%d hitVC=%@ nav=%@ stack=%lu top=%@",
              isGlobal, NSStringFromClass([hitVC class]),
              NSStringFromClass([nav class]),
              (unsigned long)(nav ? nav.viewControllers.count : 0),
              NSStringFromClass([[nav topViewController] class]));
    }
    if (nav && nav.viewControllers.count > 1) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        /* v18: no animated pop. iOS's own pop animation blocks touches for its
         * full duration and made the first -> second back feel stuck. The stack
         * change is instant; the short fade layer animation is purely visual. */
        BXQuickBackAnimation(nav.view, kCATransitionFade, nil);
        [nav popViewControllerAnimated:NO];
        BXLog(@"back: nav pop one level (quick fade) -> %@ bundle=%@",
              NSStringFromClass([[nav topViewController] class]),
              [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
        return;
    }

    id top = BXTopViewController();
    if ([top isKindOfClass:[UIViewController class]] && [top presentingViewController]) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        UIViewController *uivc = (UIViewController *)top;
        UIView *container = uivc.view.superview ?: uivc.view;
        BXQuickBackAnimation(container, kCATransitionFade, nil);
        [uivc dismissViewControllerAnimated:NO completion:nil];
        BXLog(@"back: dismiss one presented VC (quick fade) bundle=%@", [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
        return;
    }

    if (BXWKWebGoBack(window, 0)) {
        BXLog(@"back: webview go back one page bundle=%@", [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
        return;
    }

    /*
     * At the top level. Only the right-edge (edge) gesture goes home, matching
     * the tweak's original "go home from top level" promise. The global
     * left->right gesture deliberately stops here: in the field it overlapped
     * the system pop and produced two levels in one swipe (e.g. closing a
     * comment sheet AND returning to the desktop).
     */
    if (!isGlobal) {
        UIApplication *app = [UIApplication sharedApplication];
        SEL suspendSel = NSSelectorFromString(@"suspend");
        if (app && [app respondsToSelector:suspendSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [app performSelector:suspendSel];
#pragma clang diagnostic pop
            BXLog(@"back: at root, go home bundle=%@", [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
        } else {
            BXLog(@"back: at root, no home selector available");
        }
    } else {
        BXLog(@"back: at root, global stop (no go-home) bundle=%@", [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
    }
}

/* ---------------- delegate ---------------- */

static Class BXDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXEdgePanV3Delegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                NSNumber *modeNum = objc_getAssociatedObject(g, &kBXModeKey);
                NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
                BXLog(@"v37: shouldBegin enter mode=%ld", (long)mode);
                BOOL enabled = (mode == kBXModeGlobal) ? BXGlobalEnabled() : BXEdgeEnabled();
                if (!enabled) { BXLog(@"diag41: shouldBegin NO disabled mode=%ld", (long)mode); return NO; }

                /* v60: in the Files app, the native nav pan (PanCake-style
                 * handleNavigationTransition:) drives the pop for LEFT->RIGHT
                 * swipes. Only our GLOBAL window pan has the same direction, so
                 * only it stands down here to avoid a double pop. The EDGE pan
                 * (right edge, RIGHT->LEFT) is a different direction and never
                 * conflicts with the native pan, so it keeps the v42 behaviour.
                 * If native install failed, sBXFilesNativePanInstalled stays NO
                 * and BOTH window pans remain the original fallback. */
                if (BXIsFilesApp() && sBXFilesNativePanInstalled &&
                    mode == kBXModeGlobal) {
                    BXLog(@"v60: files global window-pan yields to native nav pan");
                    return NO;
                }

                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) { BXLog(@"diag41: shouldBegin NO narrow width=%.1f", width); return NO; }
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];

                /* v30: check BOTH the pan's window and the exact touch point.
                 * The keyboard window check catches swipes starting on the
                 * keyboard; the hit view check catches third-party IME keys
                 * whose views are UIInputView subclasses. Ordinary comment /
                 * search text views are NOT matched (Bilibili stays working). */
                if (BXIsKeyboardInputChain(view)) {
                    BXLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([view class]));
                    if (BXIsFilesApp()) BXLog(@"v58: files blocked by keyboard/input chain view");
                    return NO;
                }
                UIView *kbHit = BXHitViewAtPoint(view, p);
                if (kbHit && kbHit != view && BXIsKeyboardInputChain(kbHit)) {
                    BXLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([kbHit class]));
                    if (BXIsFilesApp()) BXLog(@"v58: files blocked by keyboard/input chain hit");
                    return NO;
                }

                /* v64: photo viewer (Weibo/Photos image zoom). Let the app own
                 * the touch so left->right flips the photo instead of dismissing
                 * the viewer as a back. Bilibili and Files are excluded so their
                 * (already fixed) back behaviour stays untouched; edge mode too. */
                if (mode == kBXModeGlobal && !BXIsBilibiliApp() &&
                    !BXIsFilesApp() &&
                    BXInPhotoViewerAtPoint(view, p)) {
                    BXLog(@"v64: skip global back in photo viewer");
                    return NO;
                }

                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* v40: also remember the physical screen start point. */
                objc_setAssociatedObject(g, &kBXStartScreenKey,
                                         [NSValue valueWithCGPoint:BXScreenPoint(view, p)],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* New physical gesture: clear the "already decided" flag so
                 * this swipe can fire again. */
                objc_setAssociatedObject(g, &kBXConsumedKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* Record the exact VC under the finger. This is the page the
                 * user is actually looking at; the nav owning it is the one we
                 * must pop (never guess from window.rootViewController). */
                UIViewController *hitVC = BXViewControllerAtPoint(view, p, view);
                objc_setAssociatedObject(g, &kBXHitVCKey, hitVC ?: [NSNull null],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* v58 - Bilibili comment/intro sheet: the user wants EVERY
                 * gesture inside the sheet handled by Bilibili itself (left-
                 * right flips comment<->intro, downward swipe dismisses it).
                 * Yield the whole touch so the app owns both. Only the exact
                 * LEAF VC decides; the video page STPlayerController is NOT a
                 * sheet leaf, so it keeps the untouched v42 global back and
                 * right-edge back. After the app dismisses the sheet, the next
                 * swipe lands on the video page and returns normally. */
                if (mode == kBXModeGlobal && BXIsBilibiliApp()) {
                    NSString *leaf = nil;
                    BOOL sheet = BXIsBiliSheetLeaf(hitVC, &leaf);
                    if (sheet) {
                        BXLog(@"v58: bili sheet leaf=%@ - full yield to app", leaf ?: @"?");
                        return NO;
                    }
                    BXLog(@"v58: bili leaf=%@ not sheet - keep v42 back", leaf ?: @"?");
                }

                /* Remember the list under the start point and its offset, so
                 * at the end we can tell a real scroll from a back swipe. */
                UIScrollView *sv = BXScrollViewUnderPoint(view, p, view, 0);
                if (sv) {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, sv,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey,
                                             [NSValue valueWithCGPoint:[sv contentOffset]],
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }

                BOOL ok = YES;
                if (mode == kBXModeEdge) {
                    CGFloat band = MIN(kBXEdgeBand, width * 0.4);
                    ok = (p.x >= width - band);
                    if (BXDebugLog()) BXLog(@"shouldBegin edge x=%.1f width=%.1f band=%.1f ok=%d",
                                            p.x, width, band, ok);
                } else {
                    BXLog(@"shouldBegin global x=%.1f y=%.1f", p.x, p.y);
                }
                BXLog(@"diag41: shouldBegin result mode=%ld ok=%d x=%.1f y=%.1f view=%@",
                      (long)mode, ok, p.x, p.y, NSStringFromClass([view class]));
                if (BXIsFilesApp()) {
                    BXLog(@"v58: files shouldBegin mode=%ld ok=%d hitVC=%@ view=%@",
                          (long)mode, ok, NSStringFromClass([hitVC class]),
                          NSStringFromClass([view class]));
                }
                return ok;
            } @catch (NSException *e) {
                BXLog(@"shouldBegin exception: %@", e);
                return NO;
            }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        /* Stay simultaneous with scroll views so we still receive pans that
         * begin on a list - BXHandlePan's direction filter then rejects the
         * vertical scroll. But never run together with the stock back gesture:
         * that is exactly what produced two levels in one swipe. */
        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            @try {
                /* diag41: log the competing recognizer on BOTH our pans so we
                 * can tell what B站's video page is actually doing. No behavior
                 * change: this is observation only. */
                /* Only pan-class competitors matter here. Logging every tap
                 * would flood the file and the synchronous file IO could hurt
                 * the swipe feel - which must stay exactly as v40. */
                if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                    BXLog(@"diag41: simQUERY ours=%@ other=%@ otherState=%ld",
                          NSStringFromClass([g class]), NSStringFromClass([o class]), (long)[o state]);
                }
                /* v39 - ROOT CAUSE of the Bilibili vertical-video global-back
                 * failure (field log 33: global shouldBegin passed at x=228 but
                 * ZERO Changed callbacks arrived => our pan was cancelled).
                 * The old BXIsSystemBackGesture() treated ANY
                 * UIScreenEdgePanGestureRecognizer as "the stock pop" and we
                 * returned NO (mutual exclusion). Bilibili's video player
                 * installs its OWN edge pan (also a UIScreenEdgePanGesture-
                 * Recognizer) for full-screen back. Because both our window
                 * pan and the app's edge pan wanted the same left-to-right
                 * touch and we refused to coexist, iOS let the app's pan win
                 * and CANCELLED ours -> no Changed, no back. Right-to-left
                 * swipes don't interest that edge pan, so our pan survived
                 * (they show up as tx<0). Comments/live pages lack that edge
                 * pan, so global back worked there. Exactly the symptom.
                 *
                 * Fix: only stay mutually exclusive with the REAL stock
                 * interactivePopGestureRecognizer of the visible nav (that is
                 * what prevents the historic two-level pop). Any OTHER edge
                 * pan - the app's own - is allowed to coexist. We still fire
                 * at most one back via kBXConsumedKey + BXTransitionInFlight,
                 * and if the app's own back pan is actively dragging we yield
                 * to it in BXAppNativeBackPanActive, so no double pop. */
                if ([o isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) {
                    BOOL isRealStockPop = NO;
                    @try {
                        id top = BXTopViewController();
                        UINavigationController *nav = BXFindNav(top, 0);
                        if (nav && o == [nav interactivePopGestureRecognizer]) {
                            isRealStockPop = YES;
                        }
                    } @catch (NSException *e) { /* ignore */ }
                    if (isRealStockPop) {
                        BXLog(@"diag41: simRESULT EXCLUSIVE(stock pop) other=%@", NSStringFromClass([o class]));
                        return NO;   /* keep stock pop exclusive */
                    }
                    BXLog(@"v39: coexist with app edge pan %@",
                          NSStringFromClass([o class]));
                    return YES;                      /* app's own pan: coexist */
                }
                if (BXIsSystemBackGesture(o)) return NO;
                /* v32: only the Messages cell "pin" pan may be suppressed.
                 * v31 disabled EVERY non-scroll gesture here, which also
                 * killed the compose field's tap / long-press (field would
                 * not open) and disturbed our own back pan. Now we touch a
                 * recognizer ONLY if it is a pan attached to a table/collection
                 * cell (that is the pin gesture). Taps, long-presses, text
                 * input gestures and scroll pans are never modified. */
                if (BXIsMessagesApp()) {
                    if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                        UIView *ov = [o view];
                        BOOL isScrollPan = NO;
                        if ([ov isKindOfClass:[UIScrollView class]]) {
                            isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                        }
                        if (!isScrollPan) {
                            BOOL onCell = NO;
                            UIView *v = ov;
                            int depth = 0;
                            while (v && depth++ < 6) {
                                if ([v isKindOfClass:[UITableViewCell class]] ||
                                    [v isKindOfClass:[UICollectionViewCell class]]) {
                                    onCell = YES;
                                    break;
                                }
                                v = [v superview];
                            }
                            if (onCell) {
                                UIGestureRecognizerState os = [o state];
                                if (os == UIGestureRecognizerStateBegan || os == UIGestureRecognizerStateChanged) {
                                    BXLog(@"messages: suppress gesture %@ state=%ld",
                                          NSStringFromClass([o class]), (long)os);
                                    [o setEnabled:NO];
                                    UIGestureRecognizer *weakO = o;
                                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                                                   dispatch_get_main_queue(), ^{
                                        [weakO setEnabled:YES];
                                    });
                                }
                            }
                        }
                    }
                    return YES;
                }
            } @catch (NSException *e) {
                /* ignore */
            }
            return YES;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");

        /* No failure dependency in either direction. Declaring both
         * "require failure of" and "be required to fail by" for the same
         * system gesture is a circular dependency that UIKit resolves
         * arbitrarily. Mutual exclusion in shouldRecognizeSimultaneously +
         * disabling the stock pop at shouldBegin is deterministic. */
        IMP reqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRequireFailureOfGestureRecognizer:),
                        reqIMP, "B@:@@");

        IMP beReqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldBeRequiredToFailByGestureRecognizer:),
                        beReqIMP, "B@:@@");

        objc_registerClassPair(cls);
    });
    return cls;
}

static id BXDelegate(void) {
    static id delegate = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = BXDelegateClass();
        if (c) delegate = [[c alloc] init];
    });
    return delegate;
}

/* ---------------- gesture action ---------------- */

static void BXHandlePan(UIPanGestureRecognizer *pan) {
    /* Fire as soon as the finger travels far enough (Changed), so the page
     * starts returning while the finger is still moving - like the system's
     * interactive pop, which tracks the finger instead of waiting for lift-off.
     * Ended stays as a fallback for slow swipes that never reach the threshold
     * until release. One physical gesture = at most one back (kBXConsumedKey). */
    UIGestureRecognizerState st = pan.state;

    /* diag41: record Began / Cancelled / Failed BEFORE the state filter.
     * Began = the touch DID reach our recognizer.
     * Cancelled/Failed = our recognizer lost the competition to another
     * gesture (or its view was removed) - this is the direct evidence that
     * distinguishes "competition lost" from "direction gate rejected". */
    NSNumber *_diagMode = objc_getAssociatedObject(pan, &kBXModeKey);
    long _diagM = _diagMode ? [_diagMode integerValue] : -1;
    if (st == UIGestureRecognizerStateBegan) {
        BXLog(@"diag41: pan BEGAN mode=%ld touch reached our recognizer", _diagM);
        if (BXIsFilesApp()) BXLog(@"v58: files pan BEGAN mode=%ld", _diagM);
        return;
    }
    if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        CGPoint _dt = [pan translationInView:[pan view]];
        BXLog(@"diag41: pan TERMINATED mode=%ld state=%ld tx=%.1f ty=%.1f (COMPETITION LOST)",
              _diagM, (long)st, _dt.x, _dt.y);
        if (BXIsFilesApp()) BXLog(@"v58: files pan TERMINATED state=%ld tx=%.1f",
                                  (long)st, _dt.x);
        return;
    }
    if (st != UIGestureRecognizerStateChanged && st != UIGestureRecognizerStateEnded) return;

    /* v37: unconditional entry trace. v36's log had shouldBegin but no
     * Changed/Ended line at all on the short-video page, so we could not tell
     * whether the pan was cancelled by a competing recognizer or rejected by
     * the direction gate. This line makes that visible. */
    NSNumber *_dbgMode = objc_getAssociatedObject(pan, &kBXModeKey);
    CGPoint _dbgT = [pan translationInView:[pan view]];
    CGPoint _dbgNow = BXScreenPoint([pan view], [(UIPanGestureRecognizer *)pan locationInView:[pan view]]);
    NSValue *_dbgSS = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    CGPoint _dbgS = _dbgSS ? [_dbgSS CGPointValue] : _dbgNow;
    CGPoint _dbgScreenDelta = CGPointMake(_dbgNow.x - _dbgS.x, _dbgNow.y - _dbgS.y);
    BXLog(@"v40: pan in mode=%ld st=%ld tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f",
          (long)(_dbgMode ? [_dbgMode integerValue] : -1), (long)st,
          _dbgT.x, _dbgT.y, _dbgScreenDelta.x, _dbgScreenDelta.y);

    /* Already made a decision for this gesture (fired a back or skipped a
     * scroll) - ignore every later Changed/Ended callback from the same swipe. */
    if (objc_getAssociatedObject(pan, &kBXConsumedKey)) return;

    sCurrentPan = pan;
    NSNumber *modeNum = objc_getAssociatedObject(pan, &kBXModeKey);
    NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
    BOOL isGlobal = (mode == kBXModeGlobal);

    if (isGlobal ? !BXGlobalEnabled() : !BXEdgeEnabled()) return;

    UIView *view = [pan view];
    if (!view) return;

    CGPoint t = [pan translationInView:view];
    CGPoint v = [pan velocityInView:view];
    NSValue *startValue = objc_getAssociatedObject(pan, &kBXStartKey);
    CGPoint start = startValue ? [startValue CGPointValue] : [pan locationInView:view];

    /* v40: for GLOBAL mode judge direction/distance in physical SCREEN space.
     * A full-screen video window can carry a transform, in which case t.x has
     * the wrong sign even though the finger really moved left-to-right. Screen
     * delta is transform-immune. On normal pages sd == t, so the v19 feel is
     * byte-for-byte unchanged. EDGE mode keeps the original in-view math. */
    CGPoint sd = t;
    CGPoint sv = v;
    NSValue *ssVal = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    if (isGlobal && ssVal) {
        CGPoint nowScreen = BXScreenPoint(view, [(UIPanGestureRecognizer *)pan locationInView:view]);
        CGPoint sStart = [ssVal CGPointValue];
        sd = CGPointMake(nowScreen.x - sStart.x, nowScreen.y - sStart.y);
        /* velocity is a vector: transform its x by the same horizontal sign
         * the window applies, derived from screen dx vs view tx. */
        if (fabs(t.x) > 4.0) {
            sv.x = (sd.x >= 0) ? fabs(v.x) : -fabs(v.x);
        }
    }

    /* Direction must be horizontal. On Changed use only the strict distance
     * gate (never the velocity shortcut) so a twitchy list scroll can't fire
     * mid-swipe; on Ended keep the original short-travel + speed feel. */
    /* v71: 返回范围只管距离门限（52 / 36 × range），默认 1.0 与 v64 逐条一致。
     *   range < 1 → 距离更短，Ended 仍保留 v64 的速度捷径
     *   range > 1 → 只认距离：必须滑够 trigDist，快速轻扫也不再触发
     * 返回速度滑条已改为只管返回动画时长，不参与手势判定。 */
    BXEnsureSliderPrefs();
    CGFloat trigDist = kBXTriggerDistance * sBXRangeScale;
    CGFloat changedDist = kBXChangedTriggerDist * sBXRangeScale;
    BOOL rangeStrict = (sBXRangeScale > 1.005);

    CGPoint d = isGlobal ? sd : t;
    BOOL horizontal = (fabs(d.y) <= fabs(d.x) * kBXDirectionRatio + 8.0);
    BOOL dirOK = isGlobal ? (d.x >= trigDist * 0.55)
                          : (d.x <= -trigDist * 0.55);
    BOOL fastEnough = isGlobal ? (sv.x >= kBXVelocityGate) : (v.x <= -kBXVelocityGate);
    BOOL enough;
    if (st == UIGestureRecognizerStateChanged) {
        /* v15: fire earlier on Changed so a quick short swipe is not dropped.
         * Still requires horizontal dominance (checked below), so scrolling a
         * list cannot fire this. */
        enough = dirOK && (fabs(d.x) >= changedDist);
    } else {
        enough = dirOK && (fabs(d.x) >= trigDist || (!rangeStrict && fastEnough));
    }

    if (!isGlobal && startValue) {
        CGFloat band = MIN(kBXEdgeBand, CGRectGetWidth(view.bounds) * 0.4);
        if (start.x < CGRectGetWidth(view.bounds) - band) enough = NO;
    }

    /* A real back swipe on a list leaves contentOffset alone; an actual scroll
     * moves it. If the list under the finger scrolled, this gesture is a scroll
     * - consume it so neither this Changed nor the later Ended fires a back.
     *
     * v35: judge only the axis that matters for THIS gesture. A back swipe is
     * horizontal, so only a HORIZONTAL contentOffset change can mean a real
     * horizontal scroll that should win. Vertical jitter is irrelevant here:
     * short-video feeds (Bilibili's video feed, swipeback-29.log) leave a
     * vertical scroll container whose contentOffset.y drifts 7-25px during a
     * horizontal back swipe; summing |dx|+|dy| mistook that for a scroll and
     * swallowed every back swipe on the video page (while comments/live, which
     * have no such drifting container, still worked). Pure vertical scrolling
     * is already rejected by the horizontal-dominance gate above, so ignoring
     * dy here loses no protection. */
    if (isGlobal) {
        /* v37 - root cause of "Bilibili short-video global back still dead":
         * contentOffset drift is NOT a reliable scroll signal on a full-screen
         * video feed. The feed sits in a nested paging scroll view whose
         * contentOffset.x shifts a few points whenever the app's own pan
         * reacts to the SAME left-to-right touch. Every v19..v36 variant of
         * this check (|dx|+|dy|>6, movedX>12, v36's clearlyHorizontalBack)
         * swallowed those swipes on the video page while comments/live pages
         * kept working. Pure vertical scrolling is already rejected by the
         * horizontal+dirOK gate above (t.x must be >= 28 and horizontal), so
         * this contentOffset check adds no protection - only regressions.
         * Keep the observation in the log, but never consume a global swipe
         * because of it. Edge mode is untouched (no app pan there). */
        UIScrollView *sv = objc_getAssociatedObject(pan, &kBXScrollViewKey);
        NSValue *startOffValue = objc_getAssociatedObject(pan, &kBXStartOffsetKey);
        if (sv && startOffValue) {
            CGPoint nowOff = [sv contentOffset];
            CGPoint startOff = [startOffValue CGPointValue];
            CGFloat movedX = fabs(nowOff.x - startOff.x);
            CGFloat movedY = fabs(nowOff.y - startOff.y);
            if (movedX > 12.0 || movedY > 12.0) {
                BXLog(@"v37: ignore list drift for global back movedX=%.1f movedY=%.1f tx=%.1f",
                      movedX, movedY, t.x);
            }
        }
    }

    if (!horizontal || !enough) {
        /* Not there yet on Changed: leave the gesture unconsumed so a later
         * Changed (or Ended) can still fire. v16: log every rejected Ended
         * unconditionally - a dropped quick swipe was invisible before because
         * this line sat behind the debug switch, which hid the actual cause. */
        if (st == UIGestureRecognizerStateEnded) {
            BXLog(@"ignore mode=%ld st=ended h=%d e=%d start=%.1f tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f vx=%.1f vy=%.1f",
                  (long)mode, horizontal, enough, start.x, t.x, t.y, d.x, d.y, v.x, v.y);
            if (BXIsFilesApp()) BXLog(@"v58: files gate reject horizontal=%d enough=%d sdx=%.1f",
                                      horizontal, enough, d.x);
        }
        return;
    }

    /* v19: when the app is already handling the swipe with its own global
     * back pan (Xiaohongshu, etc.), let it own the gesture. Firing ours too
     * produced two levels / a stuck feel. Consume this swipe so neither this
     * Changed nor the following Ended adds a second back. The short window
     * also covers the case where the app's pan ends a moment before ours is
     * evaluated. Edge mode is untouched (no app gesture there). */
    if (isGlobal) {
        UIView *hit = BXHitViewAtPoint(view, start);
        BOOL appActive = BXAppNativeBackPanActive(pan, hit ?: view);
        CFAbsoluteTime now0 = CFAbsoluteTimeGetCurrent();
        if (!appActive && sAppNativePanAt > 0 && now0 - sAppNativePanAt < 0.20) {
            appActive = YES;
            BXLog(@"yield: app native back pan just ended dt=%.2f", now0 - sAppNativePanAt);
        }
        if (appActive) {
            sAppNativePanAt = now0;
            objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (BXIsFilesApp()) BXLog(@"v58: files YIELD to app-native-back pan - skipped");
            return;
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFire < kBXBackCooldown) {
        BXLog(@"cooldown ignore dt=%.2f", now - sLastFire);
        return;
    }
    sLastFire = now;

    /* Decide once: mark consumed before performing so no later callback of
     * this same gesture can add a second level. */
    objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BXLog(@"recognize mode=%@ state=%@ tx=%.1f ty=%.1f vx=%.1f vy=%.1f startX=%.1f",
          isGlobal ? @"global" : @"edge",
          st == UIGestureRecognizerStateChanged ? @"changed" : @"ended",
          t.x, t.y, v.x, v.y, start.x);
    if (BXIsFilesApp()) BXLog(@"v58: files RECOGNIZED mode=%@ - about to BXPerformBack",
                              isGlobal ? @"global" : @"edge");

    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

    /* Do the real one-level back directly (BXRouter +routeTap needs a tapID
     * context and was proven a no-op in the field). */
    BXLog(@"perform one-step back mode=%@", isGlobal ? @"global" : @"edge");
    BXPerformBack(isGlobal);
}

static void BXAddActionMethod(void) {
    Class cls = BXDelegateClass();
    if (!cls) return;
    IMP imp = imp_implementationWithBlock(^(id me, UIPanGestureRecognizer *pan) {
        BXHandlePan(pan);
    });
    class_addMethod(cls, @selector(bx_handlePanV3:), imp, "v@:@");
}

/* ---------------- window installation ---------------- */

static void BXInstallOnWindow(UIWindow *window) {
    if (![window isKindOfClass:[UIWindow class]]) return;
    /* v77: 黑名单命中就完全不挂识别器——该 App 里插件等于没安装，触摸也不会
     * 经过我们的手势。用户在设置页取消屏蔽后回到该 App，didBecomeActive 会再
     * 次扫描窗口并装上，不需要重启。 */
    if (BXAppBlocked()) return;
    if (objc_getAssociatedObject(window, &kBXInstalledKey)) return;

    id delegate = BXDelegate();
    if (!delegate) return;

    BOOL hasEdge = NO;
    BOOL hasGlobal = NO;
    for (UIGestureRecognizer *g in [window gestureRecognizers]) {
        if (!objc_getAssociatedObject(g, &kBXPanKey)) continue;
        NSNumber *m = objc_getAssociatedObject(g, &kBXModeKey);
        if (m && [m integerValue] == kBXModeGlobal) hasGlobal = YES;
        else hasEdge = YES;
    }

    if (!hasEdge) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        /* Cancel the underlying view's touches as soon as this pan recognizes.
         * With NO, a swipe that starts on a button/cell let the button also
         * receive touchesEnded -> it fired (e.g. opening the choicy plugin page)
         * at the same time our back gesture popped a level. YES means the
         * button gets touchesCancelled instead, so a swipe only goes back.
         * A plain tap has no movement -> the pan never leaves Possible and the
         * button still works; list scrolling is driven by the scroll view's
         * OWN recognizer, which is unaffected by this flag. */
        [pan setCancelsTouchesInView:YES];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeEdge), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    if (!hasGlobal) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        /* See edge pan: YES stops a swipe starting on a button/cell from also
         * tapping that button. Plain taps and scroll-view scrolling unaffected. */
        [pan setCancelsTouchesInView:YES];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeGlobal), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXLog(@"installed pans on window %@ edge=%d global=%d cancelsTouches=1",
          NSStringFromClass([window class]), hasEdge, hasGlobal);
}

static void BXSweepWindows(void) {
    /* v78: 被屏蔽时不挂自己的手势，但要把 Sileo 那份独立 dylib 也一起挡住。
     * 那份 dylib 比我们后加载，所以这里每次扫窗口都补一次闸（装成即永久停止）。 */
    BXGateSileoFix();
    if (BXAppBlocked()) return;
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows]) BXInstallOnWindow(w);
    UIWindow *key = BXKeyWindow();
    if (key) BXInstallOnWindow(key);
}

/* v35: Path-A blacklist/whitelist editor lives in BXAppListHook.xm. */
extern void BXALInstallAppListHook(void);

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.springboard"]) {
            /* v82: SpringBoard 不装手势，只当黑名单的「广播源」：它没沙箱，
             * 偏好一定读得到，App 侧一问就答。除此之外和以前一样直接返回。 */
            BXBLDistBoot(YES);
            return;
        }

        /* v82: 先挂上黑名单广播的收发，后面第一次判定才可能拿到缓存。 */
        BXBLDistBoot(NO);

        /* v87-optout: 被屏蔽的第三方 App 里彻底不注入——constructor 直接返回，
         * 不装任何 hook / 识别器 / observer / probe。这才是「屏蔽=插件不作用」：
         * 之前运行时门控虽然不返回，但信息 App 的手势抑制 hook、微博的转场
         * hook 依旧装着，才会卡屏 / 标题栏重影。名单走和运行时门控完全相同的
         * BXComputeBlocked()（偏好域 ∪ 共享 plist ∪ SB 广播，沙盒可见），名单一致。
         * 系统 App（含 SpringBoard）不受此限，避免影响名单广播与系统手势。 */
        if (bid.length > 0 && BXComputeBlocked()) {
            BXLog(@"v87: LOAD OPT-OUT bid=%@ - zero hooks installed (no gesture/nav/transition hook)", bid);
            return;
        }

        /* v61: earliest possible probe. Written before ANY other call so that
         * even if a later hook crashes in a given process we still get proof
         * the dylib was loaded there (and which bundle it saw). */
        BXLog(@"v64: PROBE ctor entered bundle=%@ files=%d", bid ?: @"?", BXIsFilesApp());
        NSLog(@"[BXEdgeSwipeBack] v64: PROBE ctor entered bundle=%@ files=%d",
              bid ?: @"?", BXIsFilesApp());

        BXAddActionMethod();
        BXLog(@"init v64.0.0 bundle=%@", bid ?: @"?");
        /* v78: 记录本进程是否被黑名单屏蔽 + 条目数 + 读取来源 + 实际内容。
         * src=0 走 cfprefsd，1 走共享 plist 文件，-1 两个都没读到（黑名单为空）。
         * ids 就是黑名单里存的 bundle id 原文，直接对照设置里那个 App 的真实 id。 */
        BXLog(@"v78: blocked=%d black=%lu white=%lu src=%ld bundle=%@ blackIds=%@ whiteIds=%@",
              BXAppBlocked(), (unsigned long)sBXBlackN, (unsigned long)sBXWhiteN,
              (long)sBXBlackSrc, bid ?: @"?",
              BXIDListDump(sBXBlackIDs), BXIDListDump(sBXWhiteIDs));
        BXLog(@"log file: %@", BXLogPath());

        /* v60: PanCake-style native nav back, Files app only. Hook
         * _layoutTopViewController so every pushed page gets the native pop
         * pan on its own view. Other apps are never swizzled. */
        if (BXIsFilesApp()) {
            BXFilesSwizzleNav();
        }

        NSLog(@"[BXEdgeSwipeBack] v64 init bundle=%@ files=%d log=%@",
              bid ?: @"?", BXIsFilesApp(), BXLogPath());

        /* v78: 只要这个进程里存在 Preferences.framework 的 PSListController 就
         * 装「黑名单」页面钩子。原来只认 bundle id == com.apple.Preferences，
         * roothide / 多巴胺这类越狱会把主 bundle 路径重映射，某些情况下这个
         * 字符串判定拿不到，导致页面永远是我们没改过的原版。
         * 其它 App 里 objc_getClass 返回空，一次查表就跳过，不产生任何定时器。 */
        BOOL mightHostPrefs = [bid isEqualToString:@"com.apple.Preferences"] ||
                              objc_getClass("PSListController") != Nil;
        BXLog(@"v78: applist install mightHostPrefs=%d pslist=%d bundle=%@",
              mightHostPrefs, objc_getClass("PSListController") != Nil, bid ?: @"?");
        if (mightHostPrefs) {
            for (NSNumber *d in @[@0.0, @0.5, @2.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                               (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    BXALInstallAppListHook();
                });
            }
        }

        /* v80: 顺手把自带黑名单面板 bundle 的落地情况写进日志（一次性的）。 */
        BXProbeBLBundle();

        /* v78: 那份独立 dylib 的类在本 dylib 之后才注册，ctor 这次可能扑空。
         * 补两次一次性延迟重试（dispatch_after，不留定时器，不影响耗电）。 */
        for (NSNumber *d in @[@0.6, @2.5]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                           (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (!sBXSileoFixGated) BXGateSileoFix();
            });
        }

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
        NSMutableArray *tokens = [NSMutableArray array];

        [tokens addObject:[center addObserverForName:UIWindowDidBecomeKeyNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXInstallOnWindow((UIWindow *)[note object]);
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidBecomeActiveNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidFinishLaunchingNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        sNotificationTokens = [tokens copy];

        for (NSNumber *delay in @[@0.2, @1.0, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BXSweepWindows();
            });
        }
    }
}
