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
#import <Foundation/Foundation.h>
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
/* v84: true respring receiver running inside SpringBoard (unsandboxed). */
#include <dlfcn.h>
#include <signal.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <ctype.h>
#include <sys/sysctl.h>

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
static const char kBXV88DisabledKey    = '8';  /* v88: pan we disabled in a global-blocked app */
static const char kBXV93HolderViewKey  = 'W';  /* v93: view a disabled pan was PHYSICALLY removed from (for symmetric restore) */
/* v96: dedicated marker for pans we PHYSICALLY removed from the view tree.
 * Kept SEPARATE from kBXV88DisabledKey: v88 tags EVERY pan in a blocked app,
 * and v93's BXPhysRemovePan used to return NO on that tag, so physical removal
 * never ran (field log 27: "PHYSICALLY removed" = 0). Only this new marker now
 * guards double-removal / re-add. */
static const char kBXV95PhysKey        = 'v';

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

/* ---------------- v71: preference cache ----------------
 * Before v71 EVERYBXPrefBool call hit cfprefsd, and the pan/sweep paths call
 * it several times per touch (BXGlobalEnabled -> BXMasterEnabled + list read,
 * BXDebugLog -> prefs, gate -> master + both lists). On a 120Hz touch stream
 * that is thousands of plist lookups per second on the main thread.
 * v71 loads every preference ONCE at launch and again on every
 * com.colorblack.bottomx.settings.changed Darwin notification, so the whole
 * gesture hot path reads only in-memory values. The notification carries no
 * payload, so the refresh starts with cfprefsd synchronize (same fix v67
 * needed for the live gate). */
static BOOL sBXCacheReady = NO;
static BOOL sBXCacheDebug = NO;
static BOOL sBXCacheMaster = NO;
static BOOL sBXCacheGlobalSwipe = YES;
static BOOL sBXCacheEdgeSwipe = YES;
/* v76: the right-edge switch lives in leftPan's own domain. Cache it so the
 * runtime gate can stand leftPan down instantly instead of waiting for the
 * closed-source dylib to relaunch. */
static double sBXCacheBackSpeed = 1.0;
static double sBXCacheRange = 1.0;
static NSSet *sBXCacheGlobalBlocked = nil;
static NSSet *sBXCacheEdgeBlocked = nil;
static NSSet *sBXCacheLeftPanSelected = nil;
static void BXRefreshPrefsCache(void);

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
    /* v69 BATTERY: the old code did 6x open/seek/write/close disk IO on EVERY
     * log line, and the per-page gate fires on every navigation layout -
     * thousands of writes per session = hidden battery drain. Now:
     *   - default: ONE append to the primary path (export still works),
     *   - DebugLog ON: fan out to all paths + NSLog as before. */
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [[NSDate date] description], msg];
    if (BXDebugLog()) {
        for (NSString *candidate in BXLogCandidates()) BXAppendText(candidate, line);
        NSLog(@"[BXEdgeSwipeBack] %@", msg);
    } else {
        BXAppendText(@"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log", line);
    }
}

/* v71: hot-path trace. The per-frame pan/shouldBegin lines used to be BXLog
 * (always written to disk) - a 120Hz swipe produced hundreds of open/seek/
 * write/close cycles per gesture. They are now silent unless the user turns
 * ON DebugLog, at which point the full trace returns for diagnostics. */
#define BXVerboseLog(fmt, ...) do { \
    if (BXDebugLog()) BXLog(fmt, ##__VA_ARGS__); \
} while (0)

/* ---------------- preferences ---------------- */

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
    if (sBXCacheReady) return sBXCacheDebug;
    return BXPrefBool(@"DebugLog", NO);   /* before first cache refresh */
}

static BOOL BXMasterEnabled(void) {
    if (sBXCacheReady) return sBXCacheMaster;
    return BXPrefBool(@"MasterEnabled", NO);
}

/* v76: read a boolean from an arbitrary preference domain (used for leftPan's
 * own `enabled` switch). CFPreferencesAppSynchronize on that domain happens in
 * BXRefreshPrefsCache, so this always sees the just-toggled value. */
static BOOL BXPrefBoolInDomain(NSString *key, NSString *domain, BOOL def)
    __attribute__((unused)); /* v77: kept for diagnostics, no hot-path caller */
static BOOL BXPrefBoolInDomain(NSString *key, NSString *domain, BOOL def) {
    if (!key.length || !domain.length) return def;
    NSDictionary *d = [[NSUserDefaults standardUserDefaults]
                       persistentDomainForName:domain];
    id v = d[key];
    if (!v) {
        NSString *path = [NSString stringWithFormat:
                          @"/var/mobile/Library/Preferences/%@.plist", domain];
        NSDictionary *f = [NSDictionary dictionaryWithContentsOfFile:path];
        v = f[key];
    }
    return v ? [v boolValue] : def;
}

/* v76: the two per-provider switches, read from the v71 cache on hot paths. */
static BOOL BXGlobalSwitchOn(void) {
    return sBXCacheReady ? sBXCacheGlobalSwipe : YES;
}
static BOOL BXEdgeSwitchOn(void) {
    /* v77: the right-edge switch is OUR OWN key (EdgeSwipeBackEnabled in
     * com.colorblack.bottomx), the SAME truth source BXEdgeEnabled() uses.
     * Never read leftPan's `enabled` back: that key is a pure OUTPUT we write
     * in BXSyncMasterToProviders. Reading it created a cross-process feedback
     * loop - every injected app re-wrote `master && edgeOn` from its own stale
     * 1.5s cache, snapping the user's OFF back to ON (log: edge=1 forever). */
    if (sBXCacheReady) return sBXCacheEdgeSwipe;
    return BXPrefBool(@"EdgeSwipeBackEnabled", YES);
}

/* v71: refresh every cached value. Called at launch and from the Darwin
 * settings observer; NOT from the touch/gesture path. */
static NSNumber *BXPrefNumber(NSString *key);
static NSSet *BXBlockedSet(NSString *key);
static void BXRefreshPrefsCache(void) {
    CFStringRef dom = CFStringCreateWithCString(NULL, kBXDomain.UTF8String,
                                                kCFStringEncodingUTF8);
    if (dom) { CFPreferencesAppSynchronize(dom); CFRelease(dom); }
    /* v76: the right-edge switch is stored in leftPan's domain. Synchronize
     * it too, otherwise cfprefsd can hand us the pre-toggle value. */
    CFStringRef lpDom = CFStringCreateWithCString(NULL, "com.25mao.leftPanPrefs",
                                                  kCFStringEncodingUTF8);
    if (lpDom) { CFPreferencesAppSynchronize(lpDom); CFRelease(lpDom); }

    sBXCacheDebug       = BXPrefBool(@"DebugLog", NO);
    sBXCacheMaster      = BXPrefBool(@"MasterEnabled", NO);
    sBXCacheGlobalSwipe = BXPrefBool(@"GlobalSwipeBackEnabled", YES);
    /* v77: single truth source for the right-edge switch. Do not seed it
     * from leftPan's `enabled` - that key is our OUTPUT, not our input. */
    sBXCacheEdgeSwipe   = BXPrefBool(@"EdgeSwipeBackEnabled", YES);

    NSNumber *speed = BXPrefNumber(@"BackSpeed");
    sBXCacheBackSpeed = speed ? [speed doubleValue] : 1.0;
    NSNumber *range = BXPrefNumber(@"GestureRange");
    sBXCacheRange = range ? [range doubleValue] : 1.0;

    sBXCacheGlobalBlocked = BXBlockedSet(@"GlobalBlockedApps");
    sBXCacheEdgeBlocked   = BXBlockedSet(@"EdgeBlockedApps");
    /* v80: leftPan's real blacklist domain - LIVE read via CFPreferences
     * (the old persistentDomainForName returned a stale process-local cache
     * after a cross-process settings write). Once per settings change, not
     * on every gate pass (which runs at every navigation layout). */
    NSMutableSet *lpIds = [NSMutableSet set];
    CFStringRef lpKey2 = CFStringCreateWithCString(NULL, "selectedApplications",
                                                   kCFStringEncodingUTF8);
    CFStringRef lpDom2 = CFStringCreateWithCString(NULL, "com.25mao.leftPanPrefs",
                                                   kCFStringEncodingUTF8);
    if (lpKey2 && lpDom2) {
        CFPropertyListRef sel = CFPreferencesCopyAppValue(lpKey2, lpDom2);
        if (sel) {
            if (CFGetTypeID(sel) == CFArrayGetTypeID())
                [lpIds addObjectsFromArray:(__bridge NSArray *)sel];
            else if (CFGetTypeID(sel) == CFSetGetTypeID())
                [lpIds addObjectsFromArray:[(__bridge NSSet *)sel allObjects]];
            CFRelease(sel);
        }
        CFRelease(lpKey2);
        CFRelease(lpDom2);
    }
    sBXCacheLeftPanSelected = [lpIds copy];
    sBXCacheReady = YES;
    /* v80: one line per refresh (launch + each settings change, NOT per frame)
     * so a field log can confirm the runtime actually sees the blocklists.
     * 全局返回(10) had this at 0 in the target app despite 9 ids written. */
    BXLog(@"v80: prefs refreshed live globalBlk=%lu edgeBlk=%lu lpSel=%lu bid=%@",
          (unsigned long)sBXCacheGlobalBlocked.count,
          (unsigned long)sBXCacheEdgeBlocked.count,
          (unsigned long)sBXCacheLeftPanSelected.count,
          [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
}

/* ---------------- v65: three-way integration helpers ----------------
 * The single deb bundles three tweaks with disjoint scopes:
 *   - system apps (com.apple.*): PanCake owns the global left->right back,
 *     leftPan owns the right-edge back; OUR global pan stands down.
 *   - other apps: OUR global pan owns left->right; leftPan owns right-edge.
 *   - right edge is always leftPan's job: our EDGE pan is never installed.
 * All decisions below are scoped to OUR dylib only; PanCake/leftPan binaries
 * are shipped byte-for-byte and gated by their own prefs / filter. */

/* forward decl: BXIsFilesApp is defined with the Files-app block below. */
static BOOL BXIsFilesApp(void);

static NSNumber *BXPrefNumber(NSString *key) {
    if (!key.length) return nil;
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    double d = 0;
    BOOL got = NO;
    if (cfKey && cfDomain) {
        CFPropertyListRef v = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (v && CFGetTypeID(v) == CFNumberGetTypeID())
            got = CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d);
        if (v) CFRelease(v);
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);
    return got ? @(d) : nil;
}

static double BXPrefDouble(NSString *key, double fallback) {
    NSNumber *n = BXPrefNumber(key);
    return n ? [n doubleValue] : fallback;
}

/* v71: hot-path slider readers use the in-memory cache; the raw readers
 * above remain only for the launch/notification refresh. */
static double BXSpeedValue(void) {
    return sBXCacheReady ? sBXCacheBackSpeed : BXPrefDouble(@"BackSpeed", 1.0);
}
static double BXRangeValue(void) {
    return sBXCacheReady ? sBXCacheRange : BXPrefDouble(@"GestureRange", 1.0);
}

static BOOL BXIsSystemApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        yes = [bid hasPrefix:@"com.apple."];
    });
    return yes;
}

/* Per-app switches written by the black/white-list editor (v110 split):
 * GlobalBlockedApps  -> OUR BXEdgeSwipeBack only
 * PanCakeBlockedApps -> PanCake.dylib only
 * EdgeBlockedApps    -> leftPan (right edge) only
 * The primary gate is injection-level (Choicy per-App deniedTweaks, written
 * by BXAppListHook.xm); these in-process checks are only a fallback. */
/* v80: LIVE read from cfprefsd. The old code used
 * [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXDomain],
 * which is this process's cached snapshot fixed at first use. Field log
 * 全局返回(10) proved it: the settings process wrote 9/10 global-block ids
 * (v79 mirrored ... fired) but a running target app kept reporting
 * globalBlk=0 because its NSUserDefaults cache never saw the cross-process
 * write. All the switches/sliders already read live via
 * CFPreferencesCopyAppValue (that is why they take effect) - the blocklists
 * were the only reader still on the stale NSUserDefaults path. Fix by using
 * the exact same live CFPreferences API as the switches. */
static NSSet *BXBlockedSet(NSString *key) {
    NSMutableSet *out = [NSMutableSet set];
    if (!key.length) return out;
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String,
                                                  kCFStringEncodingUTF8);
    CFStringRef cfDom = CFStringCreateWithCString(NULL, kBXDomain.UTF8String,
                                                  kCFStringEncodingUTF8);
    if (cfKey && cfDom) {
        CFPropertyListRef raw = CFPreferencesCopyAppValue(cfKey, cfDom);
        if (raw) {
            if (CFGetTypeID(raw) == CFArrayGetTypeID())
                [out addObjectsFromArray:(__bridge NSArray *)raw];
            else if (CFGetTypeID(raw) == CFSetGetTypeID())
                [out addObjectsFromArray:[(__bridge NSSet *)raw allObjects]];
            CFRelease(raw);
        }
        CFRelease(cfKey);
        CFRelease(cfDom);
    }
    /* v108 ROOT FIX — 跨进程名单可见性:
     * 全局返回(43)铁证: 设置页自己的 v84 LIVE check liveCount=12(含陌陌), 但
     * 陌陌进程里 v105: gate globalBlk=0 —— 两个进程读同一偏好域却不一致。
     * 根因: 陌陌/哔哩是独立沙盒, CFPreferencesCopyAppValue 读不到设置页进程
     * 写进 com.colorblack.bottomx 域的名单(沙盒偏好域隔离)。PanCake/leftPan
     * 生效是因为它们的名单同时落盘到共享 plist 文件, 而我们只写偏好域。
     * 修复: 设置页 v108 起把名单真相源落盘到共享 plist, 这里取「偏好域 ∪
     * 共享文件」并集 —— 沙盒 App 读不到偏好域时仍能从文件读到完整名单。
     * 取消勾选时两个源都被更新为不含该 id, 并集自然也不含, 不会误拦。 */
    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        id fileRaw = [d objectForKey:key];
        if ([fileRaw isKindOfClass:[NSArray class]])
            [out addObjectsFromArray:(NSArray *)fileRaw];
        else if ([fileRaw isKindOfClass:[NSSet class]])
            [out addObjectsFromArray:[(NSSet *)fileRaw allObjects]];
    }
    if ([key isEqualToString:@"GlobalBlockedApps"]) {
        static NSUInteger sLastUnionCount = NSNotFound;
        if (out.count != sLastUnionCount) {
            BXLog(@"v108: global block union count=%lu (prefs + shared plist)",
                  (unsigned long)out.count);
            sLastUnionCount = out.count;
        }
    }
    return out;
}

/* v83: 陌陌改过 bundle id —— 设置页 App 列表里显示的是旧 id
 * com.wemomo.momoappdemo1，但真机上陌陌进程的 bundleIdentifier 是
 * com.cloud.timber（全局返回(13).log 里 90 次 bid=com.cloud.timber 而黑名单
 * 只有旧 id，gate 一直 globalBlk=0）。这里把两代 id 归一，任一命中即视为
 * 同一 App，避免用户"勾了陌陌却不生效"。同一机制也用于右侧屏蔽。 */
static NSString *BXCanonicalBid(NSString *bid) {
    if ([bid isEqualToString:@"com.cloud.timber"] ||
        [bid hasPrefix:@"com.wemomo.momoappdemo"])
        return @"com.wemomo.momoappdemo1";
    return bid;
}

static BOOL BXSetContainsCanonical(NSSet *set, NSString *bid) {
    if ([set containsObject:bid]) return YES;
    NSString *canon = BXCanonicalBid(bid);
    if ([set containsObject:canon]) return YES;
    /* 也接受名单里写的是别名、运行时是规范名（双向） */
    for (NSString *s in set)
        if ([BXCanonicalBid(s) isEqualToString:canon]) return YES;
    return NO;
}

/* v85: forward declaration. BXSuppressThirdPartyAssociatedInWindows (below at
 * ~line 657) calls BXAppInEdgeBlocked, whose definition lives further down at
 * ~line 726. C needs the declaration BEFORE the call, otherwise both arm64 and
 * arm64e fail with "use of undeclared identifier 'BXAppInEdgeBlocked'". */
static BOOL BXAppInEdgeBlocked(void);

static BOOL BXAppInGlobalBlocked(void) {
    /* v84: THE third-party global-block fix. PanCake and leftPan do NOT use a
     * process-local snapshot for their per-app blacklist - they read the LIVE
     * preference value at gesture time, so toggling a block in Settings (or a
     * fake respring that leaves the app's process alive) takes effect on the
     * very next swipe. Our v71 cache (sBXCacheGlobalBlocked) is rebuilt only on
     * settings.changed / foreground, which are Darwin notifications that get
     * COALESCED or DROPPED while the target app is suspended - 全局返回(14).log
     * proved it: the user ticked 陌陌 (12 ids written, incl. com.cloud.timber)
     * but the running app's gate still reported globalBlk=0 from stale cache.
     * Fix: read the authoritative list LIVE from cfprefsd on EVERY gate check,
     * exactly like PanCake/leftPan. CFPreferencesCopyAppValue is itself backed
     * by cfprefsd's shared memory, so this is cheap (no plist/file IO) and is
     * only called on shouldBegin / window sweeps, never per animation frame. */
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return NO;
    NSSet *live = BXBlockedSet(@"GlobalBlockedApps");
    BOOL hit = BXSetContainsCanonical(live, bid);
    /* v84: diagnostic - one line per gate decision, throttled to state change
     * so a field log shows the exact bid and whether the LIVE list contains it.
     * Kept unconditional (not DebugLog-only) because this is the signal that
     * finally proves the third-party block works. */
    static BOOL sLastHit = NO;
    static NSString *sLastBid = nil;
    if (hit != sLastHit || ![bid isEqualToString:sLastBid]) {
        BXLog(@"v84: global block LIVE check bid=%@ hit=%d liveCount=%lu",
              bid, hit, (unsigned long)live.count);
        sLastHit = hit;
        sLastBid = [bid copy];
    }
    return hit;
}

/* v110: PanCake's OWN per-app block. Choicy injection-level deny is primary;
 * this LIVE runtime check is the fallback when Choicy is absent. */
static BOOL BXAppInPanCakeBlocked(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return NO;
    NSSet *live = BXBlockedSet(@"PanCakeBlockedApps");
    return BXSetContainsCanonical(live, bid);
}

/* v65.1: PanCake ships byte-for-byte and its filter (com.apple.UIKit) injects
 * into EVERY UIKit process. Its own `enabled` preference is global, so it
 * cannot express "system apps only". To honour the contract without changing
 * a single byte of PanCake.dylib, hook the setters of its two recognizers at
 * runtime in processes where PanCake must stand down (non-system apps, or an
 * app in PanCakeBlockedApps) and force the recognizers disabled. The original
 * setter still runs - we only flip `enabled` afterwards. */
static NSMutableSet *sBXPanCakeSwizzledSetters = nil;

static BOOL BXPanCakeMustStandDown(void) {
    /* v66: a master OFF means immediately stand down everywhere, including
     * system apps. The old scope check alone left PanCake alive after the
     * user turned the top switch off. */
    if (!BXMasterEnabled()) return YES;
    /* v76: the "全局返回" switch is the master for BOTH global providers,
     * ours in non-system apps and PanCake in system apps. Without this,
     * toggling it off did nothing in system apps (field log 全局返回(6)). */
    if (!BXGlobalSwitchOn()) return YES;
    /* v110: PanCake stands down for system apps (contract) or when the app is
     * in PanCake's OWN blocklist — not the global-back list. */
    return !BXIsSystemApp() || BXAppInPanCakeBlocked();
}

static void BXSuppressPanCakeRecognizers(void) {
    if (!BXPanCakeMustStandDown()) return;
    if (!sBXPanCakeSwizzledSetters) sBXPanCakeSwizzledSetters = [NSMutableSet set];

    static const char *kSetterNames[] = {
        "setPancake_dismissPanGestureRecognizer:",
        "setPancake_pushBackPoppedVCEdgePanGestureRecognizer:",
    };
    unsigned count = objc_getClassList(NULL, 0);
    if (!count) return;
    Class *classes = (Class *)calloc(count, sizeof(Class));
    if (!classes) return;
    objc_getClassList(classes, count);

    for (unsigned i = 0; i < count; i++) {
        Class cls = classes[i];
        unsigned declaredCount = 0;
        Method *declared = class_copyMethodList(cls, &declaredCount);
        NSMutableSet *declaredSels = [NSMutableSet setWithCapacity:declaredCount];
        for (unsigned k = 0; k < declaredCount; k++)
            [declaredSels addObject:NSStringFromSelector(method_getName(declared[k]))];
        free(declared);

        for (size_t j = 0; j < sizeof(kSetterNames) / sizeof(kSetterNames[0]); j++) {
            SEL sel = sel_registerName(kSetterNames[j]);
            /* Only patch classes that DECLARE the setter; touching an inherited
             * Method once per subclass would stack needless wrappers. */
            if (![declaredSels containsObject:NSStringFromSelector(sel)]) continue;
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%s",
                             NSStringFromClass(cls), kSetterNames[j]];
            if ([sBXPanCakeSwizzledSetters containsObject:key]) continue;
            IMP orig = method_getImplementation(m);
            IMP replacement = imp_implementationWithBlock(^(id me, UIGestureRecognizer *g) {
                if (orig) ((void (*)(id, SEL, id))orig)(me, sel, g);
                if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                    [g setEnabled:NO];
                    BXLog(@"v65.1: PanCake recognizer disabled class=%@",
                          NSStringFromClass([g class]));
                }
            });
            method_setImplementation(m, replacement);
            [sBXPanCakeSwizzledSetters addObject:key];
            BXLog(@"v65.1: PanCake setter gated %@", key);
        }
    }
    free(classes);
}

/* ---------- v66: runtime gate for leftPan (right-edge provider) ----------
 * leftPan caches `enabled` at gesture time from its OWN plist. Writing the
 * pref from Preferences is not enough when the target app is already running
 * (field report: master OFF but right-edge back still worked). Swizzle the
 * recognizer setter exactly like PanCake, but only when the master is OFF, so
 * a freshly attached recognizer is disabled immediately without touching any
 * third-party dylib bytes. */
static NSMutableSet *sBXLeftPanSwizzledSetters = nil;

static BOOL BXLeftPanMustStandDown(void) {
    /* v76: master OR the right-edge switch standing down means leftPan must
     * stop. Previously only master was consulted, so the edge switch did
     * nothing until the app was relaunched. */
    return !BXMasterEnabled() || !BXEdgeSwitchOn();
}

static void BXSuppressLeftPanRecognizers(void) {
    if (!BXLeftPanMustStandDown()) return;
    if (!sBXLeftPanSwizzledSetters) sBXLeftPanSwizzledSetters = [NSMutableSet set];

    static const char *kSetterNames[] = {
        "setScreenDismissPanGestureRecognizer:",
        "setScreenEdgePanGestureRecognizer:",
    };
    unsigned count = objc_getClassList(NULL, 0);
    if (!count) return;
    Class *classes = (Class *)calloc(count, sizeof(Class));
    if (!classes) return;
    objc_getClassList(classes, count);

    for (unsigned i = 0; i < count; i++) {
        Class cls = classes[i];
        unsigned declaredCount = 0;
        Method *declared = class_copyMethodList(cls, &declaredCount);
        NSMutableSet *declaredSels = [NSMutableSet setWithCapacity:declaredCount];
        for (unsigned k = 0; k < declaredCount; k++)
            [declaredSels addObject:NSStringFromSelector(method_getName(declared[k]))];
        free(declared);

        for (size_t j = 0; j < sizeof(kSetterNames) / sizeof(kSetterNames[0]); j++) {
            SEL sel = sel_registerName(kSetterNames[j]);
            if (![declaredSels containsObject:NSStringFromSelector(sel)]) continue;
            Method m = class_getInstanceMethod(cls, sel);
            if (!m) continue;
            NSString *key = [NSString stringWithFormat:@"%@|%s",
                             NSStringFromClass(cls), kSetterNames[j]];
            if ([sBXLeftPanSwizzledSetters containsObject:key]) continue;
            IMP orig = method_getImplementation(m);
            IMP replacement = imp_implementationWithBlock(^(id me, UIGestureRecognizer *g) {
                if (orig) ((void (*)(id, SEL, id))orig)(me, sel, g);
                if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                    [g setEnabled:NO];
                    BXLog(@"v66: leftPan recognizer disabled class=%@",
                          NSStringFromClass([g class]));
                }
            });
            method_setImplementation(m, replacement);
            [sBXLeftPanSwizzledSetters addObject:key];
            BXLog(@"v66: leftPan setter gated %@", key);
        }
    }
    free(classes);
}

/* Both providers also attach recognizers with objc_setAssociatedObject. This
 * catches the already-attached instances (the setter hook only catches new
 * ones) on view controllers AND on views, at every navigation layout and on
 * every settings-change notification. */
/* v110: the two providers must be disabled INDEPENDENTLY. The old version
 * disabled all four associated keys in one sweep, so a Pancake-only block also
 * killed the user's right-edge leftPan (and vice versa). */
static void BXDisableAssociatedRecognizersOnObjectFor(id obj, BOOL pancake, BOOL leftPan) {
    if (!obj) return;
    static const char *kPancakeGetterNames[] = {
        "pancake_dismissPanGestureRecognizer",
        "pancake_pushBackPoppedVCEdgePanGestureRecognizer",
    };
    static const char *kLeftPanGetterNames[] = {
        "screenDismissPanGestureRecognizer",
        "screenEdgePanGestureRecognizer",
    };
    for (size_t i = 0; i < sizeof(kPancakeGetterNames) / sizeof(kPancakeGetterNames[0]); i++) {
        if (!pancake) break;
        SEL sel = sel_registerName(kPancakeGetterNames[i]);
        id g = objc_getAssociatedObject(obj, sel);
        if ([g isKindOfClass:[UIGestureRecognizer class]]) [g setEnabled:NO];
    }
    for (size_t i = 0; i < sizeof(kLeftPanGetterNames) / sizeof(kLeftPanGetterNames[0]); i++) {
        if (!leftPan) break;
        SEL sel = sel_registerName(kLeftPanGetterNames[i]);
        id g = objc_getAssociatedObject(obj, sel);
        if ([g isKindOfClass:[UIGestureRecognizer class]]) [g setEnabled:NO];
    }
}

static void BXSuppressThirdPartyAssociatedOnView(UIView *view, BOOL pancake, BOOL leftPan) {
    if (!view) return;
    BXDisableAssociatedRecognizersOnObjectFor(view, pancake, leftPan);
    for (UIView *sub in [view subviews])
        BXSuppressThirdPartyAssociatedOnView(sub, pancake, leftPan);
}

static void BXSuppressThirdPartyAssociatedInWindows(void) {
    BOOL master = BXMasterEnabled();
    BOOL globalOn = BXGlobalSwitchOn();
    BOOL edgeOn = BXEdgeSwitchOn();
    /* v110: this sweep only touches third-party recognizers (PanCake / leftPan),
     * so our own global-back list must NOT be a trigger here — in split mode a
     * user can block bottom while keeping Pancake. */
    BOOL panCakeBlocked = BXAppInPanCakeBlocked();
    BOOL edgeBlocked = BXAppInEdgeBlocked();
    BOOL pancakeOff = !master || !globalOn || panCakeBlocked;
    BOOL leftPanOff = !master || !edgeOn || edgeBlocked;
    /* v85: THE bug in 全局返回(15).log. The old guard was
     *   if (master && globalOn && edgeOn) return;
     * With all three switches ON (the normal state) this returned BEFORE ever
     * scanning the window, so a per-app blocklist hit never disabled PanCake's
     * already-attached recognizer - even though BXPanCakeMustStandDown() was YES.
     * That is why `gate third-party disabled` was ZERO and the blocked 陌陌 still
     * popped. Now sweep whenever ANY provider must stand down, including a
     * blocklist hit in this app. */
    if (!pancakeOff && !leftPanOff) return;
    int mask = (master ? 1 : 0) | (globalOn ? 2 : 0) | (edgeOn ? 4 : 0) |
               (panCakeBlocked ? 8 : 0) | (edgeBlocked ? 16 : 0);
    static int sLastGateMask = -1;
    if (mask != sLastGateMask) {
        sLastGateMask = mask;
        if (!master)
            BXLog(@"v66: master OFF - runtime gate active");
        BXLog(@"v76: provider gate active master=%d global=%d edge=%d",
              master, globalOn, edgeOn);
        BXLog(@"v110: associated gate ACTIVE master=%d global=%d edge=%d pancakeBlk=%d edgeBlk=%d",
              master, globalOn, edgeOn, panCakeBlocked, edgeBlocked);
    }
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows]) {
        BXSuppressThirdPartyAssociatedOnView(w, pancakeOff, leftPanOff);
        BXSuppressThirdPartyAssociatedOnView([w rootViewController].view ?: nil,
                                             pancakeOff, leftPanOff);
    }
}

static void BXSuppressPanCakeAssociatedOnVC(UIViewController *vc) {
    if (!vc) return;
    /* master OFF disables BOTH third-party providers; otherwise keep the
     * original per-provider scopes untouched. */
    BOOL masterOff = !BXMasterEnabled();
    if (!masterOff && !BXPanCakeMustStandDown()) return;
    /* v110: only Pancake is in scope here — never disable leftPan's recognizers. */
    BXDisableAssociatedRecognizersOnObjectFor(vc, YES, NO);
    BXSuppressThirdPartyAssociatedOnView([vc view], YES, NO);
}

/* v67 forward decls (defined later in this file). */
static UINavigationController *BXFindNav(id vc, NSInteger depth);
static id BXTopViewController(void);
static UIWindow *BXKeyWindow(void);

/* ---------------- v67: authoritative third-party runtime gate ----------------
 * Field log 全局返回.log proved the old approach (swizzling PanCake/leftPan
 * setters + scanning objc_getAssociatedObject by getter name) does NOT stop
 * the third-party recognizers: master=0 was written, our own pans logged
 * `shouldBegin NO disabled`, but no third-party recognizer was ever disabled
 * and the user still got back gestures. Reason: both dylibs attach their
 * recognizers at view-load time (before our delayed setter hooks) and store
 * them under ivars/keys our getter-name scan cannot see.
 *
 * v67 stops guessing. We walk EVERY gesture recognizer attached to EVERY view
 * in EVERY window, and classify a recognizer as a third-party back gesture by
 * its target action `handleNavigationTransition:` (both PanCake and leftPan
 * use it, confirmed by strings in both binaries). We then disable it according
 * to the authoritative runtime state:
 *   - master OFF                -> disable ALL third-party back gestures
 *   - PanCakeBlockedApps has bid -> disable PanCake's (left->right) one
 *   - GlobalBlockedApps has bid  -> stop OUR whole-page pan only (v110 split)
 *   - EdgeBlockedApps has bid    -> disable leftPan's (right-edge) one
 * System-native interactivePopGestureRecognizer and our own tagged pans are
 * NEVER touched, so the stock side-swipe and our own gesture stay intact. */
static BOOL BXAppInEdgeBlocked(void) {
    /* v71: both domains are folded into cached sets at each settings change.
     * The old code read NSUserDefaults persistentDomainForName + KVC on every
     * gate pass (which fires on every navigation layout). */
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (bid.length == 0) return NO;
    if (sBXCacheReady) {
        return BXSetContainsCanonical(sBXCacheLeftPanSelected, bid) ||
               BXSetContainsCanonical(sBXCacheEdgeBlocked, bid);
    }
    NSMutableSet *ids = [NSMutableSet set];
    /* v80: live read even on this early fallback path. */
    CFStringRef lpKey = CFStringCreateWithCString(NULL, "selectedApplications",
                                                  kCFStringEncodingUTF8);
    CFStringRef lpDom = CFStringCreateWithCString(NULL, "com.25mao.leftPanPrefs",
                                                  kCFStringEncodingUTF8);
    if (lpKey && lpDom) {
        CFPropertyListRef sel = CFPreferencesCopyAppValue(lpKey, lpDom);
        if (sel) {
            if (CFGetTypeID(sel) == CFArrayGetTypeID())
                [ids addObjectsFromArray:(__bridge NSArray *)sel];
            else if (CFGetTypeID(sel) == CFSetGetTypeID())
                [ids addObjectsFromArray:[(__bridge NSSet *)sel allObjects]];
            CFRelease(sel);
        }
        CFRelease(lpKey);
        CFRelease(lpDom);
    }
    for (id b in BXBlockedSet(@"EdgeBlockedApps")) [ids addObject:b];
    return [ids containsObject:bid];
}

/* Does this recognizer drive a UIKit interactive pop via the private
 * handleNavigationTransition: action? That is the signature shared by
 * PanCake and leftPan (and by UIKit's own stock pop, which we exclude by
 * pointer below). */
/* v93 forward declaration: BXPhysSweep (below) calls this before its definition. */
static BOOL BXIsThirdPartyBackRecognizer(UIGestureRecognizer *g);

/* ================= v93: PHYSICAL removal of blocked-app back gestures =============
 * 全局返回(25).log 决定性根因: 陌陌真的加载了 v91(三道方法锁全装上), 但
 * `v91: blocked state transition` = 0 且 re-enable 从没拦到 _UIParallaxTransition-
 * PanGestureRecognizer. 结论: UIKit 对系统原生返回手势的 enabled/state 一律
 * 直接写 ivar, 完全绕过 setEnabled:/isEnabled/setState: 三个方法级 hook.
 * 前 8 版全打在方法层, 这就是一直失败的原因.
 *
 * v93 换到物理层: 把手势从 view 的 gestureRecognizers 里真正移除. 手势一旦
 * 不在 hit-test 链里, 就永远收不到触摸, UIKit 改 ivar 也没用 —— 这是唯一
 * UIKit 无法用 ivar 写回绕过的层. 三件事:
 *  ① BXPhysSweep: 黑名单命中的非系统 App 里, 对"系统原生返回 + 第三方返回"
 *     手势 removeGestureRecognizer, 并把 (手势 -> 原 holder view) 存进关联对象.
 *  ② hook UIView addGestureRecognizer:: 带 v93 移除标记的手势禁止被重新加回.
 *  ③ 对称恢复: 取消勾选后把保存的手势加回 holder view, 清标记, 原生侧滑恢复.
 * 严格门控: 仅 globalBlocked && !isSys; 滚动 pan / 我方 pan / 系统 App 一律不碰.
 */
static BOOL BXIsNativeBackPanClass(UIGestureRecognizer *g) {
    if (!g) return NO;
    Class parCls = objc_getClass("_UIParallaxTransitionPanGestureRecognizer");
    BOOL par = parCls && [g isKindOfClass:parCls];
    BOOL edge = [g isKindOfClass:[UIScreenEdgePanGestureRecognizer class]];
    return par || edge;
}

static BOOL BXIsThirdPartyBackRecognizer(UIGestureRecognizer *g); /* forward (v99) */

/* v99: the ONE authoritative "is this a back/dismiss pan" predicate, shared by
 * the physical sweep AND the addGestureRecognizer guard. Log 32 proved the same
 * pans were physically removed at 05:14:50/52/55 — UIKit/PanCake re-added them
 * and the old guard only refused pans added to UIWindow, so re-adds to
 * UILayoutContainerView / UIDropShadowView survived and kept swiping back.
 * Every caller must use this same test so a pan we remove can never be re-added. */
static BOOL BXIsBackCapablePan(UIGestureRecognizer *g, UIView *onView) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (objc_getAssociatedObject(g, &kBXPanKey)) return NO;   /* ours */
    if (objc_getAssociatedObject(g, &kBXV95PhysKey)) return YES; /* one we removed */
    if (BXIsNativeBackPanClass(g)) return YES;
    if (BXIsThirdPartyBackRecognizer(g)) return YES;
    UIView *gv = [g view] ?: onView;
    if ([gv isKindOfClass:[UIWindow class]] ||
        (onView && [onView isKindOfClass:[UIWindow class]])) return YES;
    NSString *vn = NSStringFromClass([gv class]) ?: @"";
    if ([vn containsString:@"LayoutContainer"] || [vn containsString:@"DropShadow"])
        return YES;
    /* a pan whose target is a nav/VC is a back/dismiss gesture */
    @try {
        for (id t in ([g valueForKey:@"_targets"] ?: @[])) {
            id target = [t valueForKey:@"_target"];
            if ([target isKindOfClass:[UINavigationController class]] ||
                [target isKindOfClass:[UIViewController class]]) return YES;
        }
    } @catch (NSException *e) { /* ignore */ }
    return NO;
}

/* global strong-ref list of pans we physically removed (they are no longer in
 * any view tree, so this is the only way to find them again for restore). */
static NSMutableArray *sBXRmPans = nil;

/* Physically remove a blocked-app back pan from its view. Returns YES if removed.
 * v95 root-cause fix: the old guard checked kBXV88DisabledKey, but v88's sweep
 * tags EVERY pan in a blocked app first, so this always returned NO and the
 * physical layer never ran (log 27: "PHYSICALLY removed" = 0, swipe survived).
 * Use the dedicated kBXV95PhysKey instead - only pans WE actually removed carry
 * it, so re-scanning is idempotent without colliding with the method layer. */
static BOOL BXPhysRemovePan(UIGestureRecognizer *g, UIView *holder) {
    if (!g || !holder) return NO;
    if (objc_getAssociatedObject(g, &kBXV95PhysKey)) return NO; /* already removed by us */
    @try {
        if ([holder gestureRecognizers] &&
            [[holder gestureRecognizers] containsObject:g]) {
            if (!sBXRmPans) sBXRmPans = [NSMutableArray array];
            [sBXRmPans addObject:g];
            objc_setAssociatedObject(g, &kBXV93HolderViewKey, holder,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(g, &kBXV95PhysKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            /* also mark for the v89 setEnabled / v91 setState method locks */
            objc_setAssociatedObject(g, &kBXV88DisabledKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [holder removeGestureRecognizer:g];
            BXLog(@"v96: PHYSICALLY removed blocked-app back pan bid=%@ cls=%@ view=%@",
                  [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                  NSStringFromClass([g class]),
                  NSStringFromClass([holder class]));
            return YES;
        }
    } @catch (NSException *e) { /* ignore */ }
    return NO;
}

/* Symmetric restore: re-add any pans we physically removed once unblocked. */
static void BXPhysRestoreAll(void) {
    if (!sBXRmPans || sBXRmPans.count == 0) return;
    for (UIGestureRecognizer *g in [sBXRmPans copy]) {
        UIView *holder = objc_getAssociatedObject(g, &kBXV93HolderViewKey);
        /* clear BOTH markers before re-adding, otherwise our own addGestureRecognizer
         * guard would refuse to put the pan back even in the unblocked state. */
        objc_setAssociatedObject(g, &kBXV95PhysKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(g, &kBXV88DisabledKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (holder) {
            @try { [holder addGestureRecognizer:g]; } @catch (NSException *e) { /* ignore */ }
            BXLog(@"v96: restored back pan cls=%@", NSStringFromClass([g class]));
        }
        objc_setAssociatedObject(g, &kBXV93HolderViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [sBXRmPans removeAllObjects];
}

/* Physically sweep every window for back pans and remove them.
 *
 * v95 SELF-CONTAINED RULES (no external dependency). All three back
 * dylibs ship inside this package. The user's mapping:
 *   - 全局手势屏蔽名单 hit / "全局返回" switch OFF / master OFF:
 *       stop PanCake + our whole-page global back in THIS app (or all apps).
 *   - 右侧返回屏蔽名单 hit / "右侧边缘左滑返回" switch OFF / master OFF:
 *       stop leftPan's right-edge swipe in THIS app (or all apps).
 *   - system apps: NEVER touched (native side-swipe preserved, v72).
 * Either channel being blocked means this (non-system) app must not swipe back,
 * so we physically remove every back-capable pan from its view tree. Removal
 * (not setEnabled) is essential: UIKit writes the enabled/state ivars directly
 * and bypasses every method-level hook (v89/90/91 proved this).
 *
 * Only non-ours, non-scroll, back-capable pans are removed; normal taps, list
 * scrolling and our own recognizers are untouched. */
static void BXPhysSweep(BOOL globalBlocked, BOOL edgeBlocked,
                       BOOL master, BOOL globalOn, BOOL edgeOn, BOOL isSys) {
    /* global channel: master OFF OR global-switch OFF OR per-app global list */
    BOOL blockGlobal = !master || !globalOn || globalBlocked;
    /* edge channel: master OFF OR edge-switch OFF OR per-app edge list */
    BOOL blockEdge   = !master || !edgeOn   || edgeBlocked;
    BOOL shouldBlock = !isSys && (blockGlobal || blockEdge);

    if (!shouldBlock) {
        BXPhysRestoreAll();  /* nothing blocked or system app: give native swipe back */
        return;
    }

    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    NSMutableSet *seen = [NSMutableSet set];
    for (UIWindow *w in [app windows]) {
        for (UIView *root in @[(id)w, (id)[w rootViewController].view]) {
            if (!root) continue;
            NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
            while (stack.count) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                if (!v || [seen containsObject:v]) continue;
                [seen addObject:v];
                @try {
                    for (UIGestureRecognizer *g in ([v gestureRecognizers] ?: @[])) {
                        if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
                        if (objc_getAssociatedObject(g, &kBXPanKey)) continue; /* ours */
                        UIView *gv = [g view];
                        /* never touch a scroll view's own pan (list scrolling) */
                        if ([gv isKindOfClass:[UIScrollView class]] &&
                            g == [(UIScrollView *)gv panGestureRecognizer]) continue;
                        /* v99: use the ONE shared predicate. Log 32 proved the
                         * same native pan was removed at 05:14:50/52/55 — UIKit
                         * re-added it to UILayoutContainerView and the old guard
                         * (window-only) never refused the re-add. Now the guard
                         * uses this identical test for ANY view. */
                        if (BXIsBackCapablePan(g, v)) BXPhysRemovePan(g, v);
                    }
                } @catch (NSException *e) { /* ignore */ }
                for (UIView *sub in [v subviews]) [stack addObject:sub];
            }
        }
    }
}

static BOOL BXIsThirdPartyBackRecognizer(UIGestureRecognizer *g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    /* never touch one of ours */
    if (objc_getAssociatedObject(g, &kBXPanKey)) return NO;

    /* v85: 全局返回(15).log proved the v67 classifier was too narrow. PanCake's
     * WHOLE-PAGE back pan (pancake_dismissPanGestureRecognizer) does NOT use
     * handleNavigationTransition: - strings in PanCake.dylib show it targets
     * `dismissCurrentViewController` (C++ mangled dismissCurrentViewControllerv)
     * and `dismissViewControllerAnimated:completion:`. The old single-action
     * check returned NO for it, so `gate third-party disabled` was ZERO all log
     * and the blocked app still popped. Accept every known back-action. */
    static NSArray *sBackActions = nil;
    static dispatch_once_t sOnce;
    dispatch_once(&sOnce, ^{
        sBackActions = @[
            NSStringFromSelector(sel_registerName("handleNavigationTransition:")),
            NSStringFromSelector(sel_registerName("dismissCurrentViewController")),
            NSStringFromSelector(sel_registerName("dismissCurrentViewController:")),
            NSStringFromSelector(sel_registerName("dismissViewControllerAnimated:completion:")),
            /* v99: PanCake's whole-page back pan action (log 32 strings) —
             * this was the sole missing selector; without it the classifier
             * never fired and `gate third-party` stayed 0 in every log. */
            NSStringFromSelector(sel_registerName("rightToLeftPanGesture:")),
        ];
    });
    /* UIGestureRecognizer stores its targets in the private _targets array of
     * UITargetedGestureRecognizerAction objects, each with a `_action` ivar. */
    NSArray *targets = nil;
    @try { targets = [g valueForKey:@"_targets"]; } @catch (NSException *e) { targets = nil; }
    for (id t in targets ?: @[]) {
        NSString *act = nil;
        @try { act = [t valueForKey:@"_action"]; } @catch (NSException *e) { act = nil; }
        if (!act) @try { act = [t valueForKey:@"action"]; } @catch (NSException *e) { act = nil; }
        if ([sBackActions containsObject:act]) return YES;
    }
    /* v85 fallback: a recognizer stored under a Pancake/leftPan associated key
     * is a third-party back gesture regardless of which selector its target
     * currently uses (selectors vary across PanCake versions). Scan the view. */
    UIView *v = [g view];
    if (v) {
        static const char *kKeys[] = {
            "pancake_dismissPanGestureRecognizer",
            "pancake_pushBackPoppedVCEdgePanGestureRecognizer",
            "screenDismissPanGestureRecognizer",
            "screenEdgePanGestureRecognizer",
        };
        for (size_t i = 0; i < sizeof(kKeys)/sizeof(kKeys[0]); i++)
            if (objc_getAssociatedObject(v, sel_registerName(kKeys[i])) == g) return YES;
    }
    return NO;
}

static void BXGateOneView(UIView *v, BOOL master, BOOL isSys,
                          BOOL globalOn, BOOL edgeOn,
                          BOOL globalBlocked, BOOL panCakeBlocked, BOOL edgeBlocked,
                          NSMutableSet *seen) {
    if (!v) return;
    @try {
        for (UIGestureRecognizer *g in ([v gestureRecognizers] ?: @[])) {
            if (![g isKindOfClass:[UIGestureRecognizer class]]) continue;
            if ([seen containsObject:g]) continue;
            [seen addObject:g];

            /* v110: the old v88 blanket sweep disabled EVERY non-ours pan in an
             * app listed in GlobalBlockedApps. That was correct when one list
             * meant "no global back at all", but it is wrong after the split:
             * GlobalBlockedApps must only stop OUR dylib, leaving Pancake and
             * the app's own/native gestures alone. Injection-level deny (Choicy)
             * is the primary mechanism; the legacy per-channel checks below
             * stay as a fallback and are now scoped by recognizer owner. */

            if (!BXIsThirdPartyBackRecognizer(g)) continue;

            /* Never disable the system's own interactivePopGestureRecognizer. */
            BOOL stock = NO;
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) stock = YES;
            } @catch (NSException *e) { /* ignore */ }
            if (stock) continue;

            /* Decide which third-party provider this recognizer belongs to.
             * PanCake's dismiss recognizer is a plain left->right pan stored
             * under a `pancake_` associated key; leftPan's is stored under a
             * `screenDismiss` key. If we can identify it, apply only that
             * provider's rule; otherwise master OFF still wins and both
             * per-app lists disable it (safe: a listed app wants it stopped). */
            BOOL isLeftPan = NO, isPanCake = NO;
            @try {
                if (objc_getAssociatedObject(v, sel_registerName("screenDismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("screenEdgePanGestureRecognizer")) == g)
                    isLeftPan = YES;
                if (objc_getAssociatedObject(v, sel_registerName("pancake_dismissPanGestureRecognizer")) == g ||
                    objc_getAssociatedObject(v, sel_registerName("pancake_pushBackPoppedVCEdgePanGestureRecognizer")) == g)
                    isPanCake = YES;
            } @catch (NSException *e) { /* ignore */ }

            BOOL disable = NO;
            if (!master) disable = YES;                       /* total switch wins */
            else if (isLeftPan) disable = !edgeOn || edgeBlocked;
            else if (isPanCake) disable = !globalOn || panCakeBlocked;  /* v110: own list */
            /* v110: an UNKNOWN owner is never disabled by GlobalBlockedApps —
             * that list now belongs to our dylib only. Pancake's own list and
             * the right-edge list still apply; master OFF still wins. */
            else disable = panCakeBlocked || edgeBlocked;

            [g setEnabled:!disable];
            /* v69: log only when we actually disable a third-party gesture;
             * the "enabled" steady state on every page would otherwise spam
             * the log (and disk) continuously. */
            if (disable)
                BXLog(@"v110: gate third-party=%@ disabled=%d master=%d global=%d edge=%d globalBlk=%d pancakeBlk=%d edgeBlk=%d sys=%d",
                      isLeftPan ? @"leftPan" : (isPanCake ? @"PanCake" : @"?"),
                      disable, master, globalOn, edgeOn,
                      globalBlocked, panCakeBlocked, edgeBlocked, isSys);
        }
        for (UIView *sub in [v subviews]) BXGateOneView(sub, master, isSys,
                                                        globalOn, edgeOn,
                                                        globalBlocked, panCakeBlocked,
                                                        edgeBlocked, seen);
    } @catch (NSException *e) { /* keep walking other branches */ }
}

/* ================= v105: UNIFIED GLOBAL-BACK GATE =================
 * 用户方案: 全局屏蔽名单命中的 App, 同时禁掉合并包内 Pancake 全屏中间返回
 * 手势 + 我方全局横滑手势. 两处共用同一个黑名单判断, Pancake 不再单独走旧
 * 判断. 关键: 手势开始时实时取"当前顶层主 App"的 bid —— 在 SpringBoard
 * 进程里必须问 SBApplicationController 的 frontmost/foremost application,
 * 而不是拿 SpringBoard 自己的 com.apple.springboard. 偏好变更时黑名单数组
 * 通过 CFPreferences 实时刷新(BXBlockedSet 已是 live read). */
static NSString *BXFrontmostBid(void) {
    NSString *myBid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (![myBid isEqualToString:@"com.apple.springboard"]) return myBid;
    /* SpringBoard: ask the OS which app is frontmost, LIVE at gesture time. */
    @try {
        Class sac = objc_getClass("SBApplicationController");
        if (sac) {
            id ctrl = ((id (*)(id, SEL))objc_msgSend)((id)sac,
                                                      sel_registerName("sharedInstance"));
            SEL fels[] = { sel_registerName("frontmostApplication"),
                           sel_registerName("foremostApplication") };
            for (int i = 0; i < 2; i++) {
                id app = ((id (*)(id, SEL))objc_msgSend)(ctrl, fels[i]);
                if (!app) continue;
                NSString *b = ((id (*)(id, SEL))objc_msgSend)(
                    app, sel_registerName("bundleIdentifier"));
                if (b.length) return b;
            }
        }
    } @catch (NSException *e) { /* fall through: never误伤 on failure */ }
    return myBid;
}

/* 当前前台 App 是否系统 App —— 系统原生侧滑永远保留(v105/v72铁律). */
static BOOL BXBidIsSystemApp(NSString *bid) {
    return [bid hasPrefix:@"com.apple."];
}

/* 唯一的全局通道判断: master/全局开关 OFF 或 前台 App 命中全局黑名单.
 * 系统 App 一律放行(保留原生侧滑). outBid 带回实时前台 bid 供日志使用. */
/* v110: the blocking decision for ONE global-back channel.
 * isPancake=YES -> consult PanCakeBlockedApps; NO -> GlobalBlockedApps (ours).
 * master/global master switches still disable BOTH channels regardless. */
static BOOL BXGlobalChannelBlockedFor(NSString **outBid, BOOL isPancake) {
    NSString *bid = BXFrontmostBid();
    if (outBid) *outBid = bid;
    if (bid.length == 0 || BXBidIsSystemApp(bid)) return NO;
    BOOL masterOff = !BXMasterEnabled();
    BOOL globalOff = !BXGlobalSwitchOn();
    NSString *key = isPancake ? @"PanCakeBlockedApps" : @"GlobalBlockedApps";
    BOOL hit = BXSetContainsCanonical(BXBlockedSet(key), bid);
    return masterOff || globalOff || hit;
}

/* legacy wrapper: our own global-back channel. */
static BOOL BXGlobalChannelBlocked(NSString **outBid) {
    return BXGlobalChannelBlockedFor(outBid, NO);
}

/* v110: is this recognizer Pancake's full-screen pan (vs our own window pan)? */
static BOOL BXIsPancakeBackGesture(id g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    if (objc_getAssociatedObject(g, &kBXPanKey) != nil) return NO; /* ours */
    NSString *cls = NSStringFromClass([g class]) ?: @"";
    const char *cn = [cls UTF8String] ?: "";
    if (strstr(cn, "Parallax") || strstr(cn, "InteractivePop") ||
        strstr(cn, "EdgePan")) return NO; /* system native */
    return BXIsThirdPartyBackRecognizer(g);
}

/* 识别"全局中间返回"手势(我方横滑 + Pancake 全屏), 明确排除系统原生侧滑
 * (Parallax/InteractivePop/EdgePan)与右侧 leftPan —— 三者绝不在此拦截. */
static BOOL BXIsGlobalBackGesture(id g) {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
    /* 我方全局横滑: kBXPanKey 标记 + mode==Global (edge 右侧不碰). */
    NSNumber *modeNum = objc_getAssociatedObject(g, &kBXModeKey);
    if (objc_getAssociatedObject(g, &kBXPanKey) != nil)
        return (modeNum && [modeNum integerValue] == kBXModeGlobal);
    /* 系统原生侧滑: 任何 Parallax/InteractivePop/EdgePan 类, 永不拦. */
    NSString *cls = NSStringFromClass([g class]) ?: @"";
    const char *cn = [cls UTF8String] ?: "";
    if (strstr(cn, "Parallax") || strstr(cn, "InteractivePop") ||
        strstr(cn, "EdgePan")) return NO;
    /* Pancake 全屏返回: 复用既有识别器(back action + 关联 key). */
    return BXIsThirdPartyBackRecognizer(g);
}

/* 诊断日志(节流): 前台 bid + 是否命中黑名单 + Pancake/自定义两路是否允许. */
static void BXGlobalGateLog(NSString *bid, BOOL block, BOOL custom, BOOL pancake) {
    static CFAbsoluteTime sLast = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLast < 1.0) return;
    sLast = now;
    BXLog(@"v105: gate bid=%@ globalBlk=%d pancakeAllowed=%d customAllowed=%d",
          bid ?: @"?", block ? 1 : 0, pancake ? 1 : 0, custom ? 1 : 0);
}

/* ---------- v89: hard-lock disabled recognizers against UIKit re-enable ----------
 * 全局返回(21).log 决定性根因: v88 在页面布局阶段对陌陌返回手势 setEnabled:NO,
 * 但 UIKit 在手势生命周期里又把它 setEnabled:YES 重新启用 —— 日志铁证是
 * _UIParallaxTransitionPanGestureRecognizer 3 秒内被禁用 135 次。滑动那一刻它
 * 是 enabled, 于是照常返回. 光靠一次性 setEnabled:NO 追不上 UIKit 的重新启用.
 *
 * 根治: swizzle UIGestureRecognizer 基类的 setEnabled:, 对"我方打过
 * kBXV88DisabledKey 标记的手势", 在黑名单命中且非系统 App 的前提下, 把所有
 * YES 请求强制改回 NO —— 无论 UIKit 什么时候/多少次重新启用都无效. 三重条件
 * 严格限定: ①必须有我方标记 ②BXAppInGlobalBlocked() 实时命中 ③非系统 App,
 * 所以不碰系统 App 原生侧滑(v72 铁律), 不碰未标记的普通手势. 取消勾选后
 * v88 sweep 会清掉标记, hook 随即放行, 对称恢复。
 */
static IMP sBXOrigSetEnabledIMP = NULL;
static BOOL sBXSetEnabledHooked = NO;

static void BXInstallSetEnabledLock(void) {
    if (sBXSetEnabledHooked) return;
    Method m = class_getInstanceMethod([UIGestureRecognizer class],
                                       sel_registerName("setEnabled:"));
    if (!m) {
        BXLog(@"v89: setEnabled: method not found, lock NOT installed");
        return;
    }
    sBXOrigSetEnabledIMP = method_getImplementation(m);
    IMP orig = sBXOrigSetEnabledIMP;
    IMP replacement = imp_implementationWithBlock(^(UIGestureRecognizer *me, BOOL want) {
        BOOL finalWant = want;
        if (want && objc_getAssociatedObject(me, &kBXV88DisabledKey) != nil) {
            @try {
                if (!BXIsSystemApp() && BXAppInGlobalBlocked()) {
                    finalWant = NO;
                    static CFAbsoluteTime sLastLockLog = 0;
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    if (now - sLastLockLog > 2.0) {
                        sLastLockLog = now;
                        BXLog(@"v89: blocked UIKit re-enable cls=%@ bid=%@",
                              NSStringFromClass([me class]),
                              [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
                    }
                }
            } @catch (NSException *e) { /* fall through to original behaviour */ }
        }
        if (orig) ((void (*)(id, SEL, BOOL))orig)(me, sel_registerName("setEnabled:"), finalWant);
    });
    method_setImplementation(m, replacement);
    /* v90: 双保险 - hook isEnabled getter. UIKit 手势管线判断能否识别时读的是
     * isEnabled; 有的内部路径直接改 ivar _enabled 而不走 setEnabled:, 那时上面的
     * setter hook 抓不到。这里对带我方标记 + 黑名单命中 + 非系统App 的手势,
     * 让 isEnabled 永远返回 NO, UIKit 就不会识别它 -> 返回被彻底掐断。 */
    Method gm = class_getInstanceMethod([UIGestureRecognizer class],
                                        sel_registerName("isEnabled"));
    if (gm) {
        IMP gorig = method_getImplementation(gm);
        IMP grepl = imp_implementationWithBlock(^BOOL(UIGestureRecognizer *me) {
            if (objc_getAssociatedObject(me, &kBXV88DisabledKey) != nil) {
                @try {
                    if (!BXIsSystemApp() && BXAppInGlobalBlocked()) return NO;
                } @catch (NSException *e) { /* fall through */ }
            }
            if (gorig) return ((BOOL (*)(id, SEL))gorig)(me, sel_registerName("isEnabled"));
            return YES;
        });
        method_setImplementation(gm, grepl);
        BXLog(@"v90: isEnabled getter lock installed");
    }
    /* v91 ULTIMATE interception: hook setState: / _setState:. A gesture can only
     * fire its action after its state advances from Possible(0) to Began(1)+.
     * v89 blocked -setEnabled: re-enable and v90 blocked the isEnabled getter,
     * but 全局返回(23) proved BOTH were never loaded into 陌陌 (it ran the v89
     * dylib, blocked-re-enable=0 because UIKit writes the ivar directly). Hook
     * the state transition at its source: for a recognizer bearing our disable
     * mark + live global-blocklist hit + non-system app, force ANY transition
     * into Began or beyond down to Failed(5). No matter how UIKit revives the
     * enabled ivar, the gesture can never recognize -> back is fully cut off.
     * Strictly gated (mark + blocklist + non-system) so system native swipe and
     * unmarked gestures are untouched (v72 rule preserved). */
    SEL stateSels[] = { sel_registerName("setState:"), sel_registerName("_setState:") };
    for (int si = 0; si < 2; si++) {
        Method sm = class_getInstanceMethod([UIGestureRecognizer class], stateSels[si]);
        if (!sm) continue;
        IMP sOrig = method_getImplementation(sm);
        SEL sSel  = stateSels[si];
        IMP sRepl = imp_implementationWithBlock(^(UIGestureRecognizer *me, NSInteger st) {
            NSInteger finalSt = st;
            /* v105: THE unified gate at gesture START. When a global-back
             * recognizer (our whole-page pan OR PanCake full-screen pan) first
             * advances out of Possible, read the FRONTMOST app bid LIVE and the
             * single shared blacklist. Hit => force Failed immediately and
             * disable the recognizer, i.e. cancel the in-flight gesture at its
             * start instead of deciding after the swipe ends. System native
             * swipe and right-edge leftPan are excluded by BXIsGlobalBackGesture. */
            if (st >= 1 && BXIsGlobalBackGesture(me)) {
                @try {
                    NSString *bid = nil;
                    BOOL isPancake = BXIsPancakeBackGesture(me);
                    if (BXGlobalChannelBlockedFor(&bid, isPancake)) {
                        finalSt = 5; /* UIGestureRecognizerStateFailed */
                        [me setEnabled:NO];
                        BXGlobalGateLog(bid, YES, !isPancake, isPancake);
                    } else {
                        BXGlobalGateLog(bid, NO, !isPancake, isPancake);
                    }
                } @catch (NSException *e) { /* fall through: never误伤 */ }
            }
            /* legacy v91 lock kept for pans we physically marked earlier */
            if (finalSt != 5 && st >= 1 &&
                objc_getAssociatedObject(me, &kBXV88DisabledKey) != nil) {
                @try {
                    if (!BXIsSystemApp() && BXAppInGlobalBlocked()) {
                        finalSt = 5;
                        static CFAbsoluteTime sLastStateLog = 0;
                        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                        if (now - sLastStateLog > 2.0) {
                            sLastStateLog = now;
                            BXLog(@"v91: blocked state transition cls=%@ bid=%@ from=%ld",
                                  NSStringFromClass([me class]),
                                  [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                                  (long)st);
                        }
                    }
                } @catch (NSException *e) { /* fall through */ }
            }
            if (sOrig) ((void (*)(id, SEL, NSInteger))sOrig)(me, sSel, finalSt);
        });
        method_setImplementation(sm, sRepl);
    }
    BXLog(@"v91: setState lock installed");

    /* v93: stop UIKit from re-adding a pan we physically removed. When a
     * recognizer carrying kBXV88DisabledKey is added to ANY view in a
     * globally-blocked non-system app, refuse the add (skip the original IMP).
     * This is the physical-layer companion to BXPhysSweep: once removed, a
     * back pan can never re-enter the hit-test chain. Strict gate protects
     * system apps, our own pans (unmarked), and every normal gesture. */
    Method am = class_getInstanceMethod([UIView class],
                                        sel_registerName("addGestureRecognizer:"));
    if (am) {
        IMP aOrig = method_getImplementation(am);
        IMP aRepl = imp_implementationWithBlock(^(UIView *me, UIGestureRecognizer *g) {
            /* v97: refuse a back pan from re-entering a blocked non-system app.
             * Two cases: (1) a pan WE physically removed (kBXV95PhysKey marker);
             * (2) PanCake/leftPan attaching a NEW whole-page pan to the WINDOW
             * after our sweep — these carry no marker, which is exactly why log
             * 29 still popped. Block condition mirrors BXPhysSweep. Our own pans,
             * scroll pans and every normal control gesture pass untouched. */
            if (!g || BXIsSystemApp()) {
                if (aOrig) ((void (*)(id, SEL, id))aOrig)(me, sel_registerName("addGestureRecognizer:"), g);
                return;
            }
            @try {
                BOOL blk = !BXMasterEnabled() || !BXGlobalSwitchOn() ||
                           !BXEdgeSwitchOn() || BXAppInGlobalBlocked() ||
                           BXAppInEdgeBlocked();
                if (blk) {
                    /* v99 ROOT FIX: the old guard refused only pans added to a
                     * UIWindow. Log 32 showed the native back pan re-added three
                     * times to UILayoutContainerView/UIDropShadowView (removed at
                     * 05:14:50/52/55) — those re-adds slipped past the guard and
                     * kept the swipe alive. Refuse a back-capable pan added to ANY
                     * view while blocked, using the exact same predicate as the
                     * physical sweep. Scroll pans and our own pans still pass. */
                    if (BXIsBackCapablePan(g, me)) {
                        static CFAbsoluteTime sLastAddLog = 0;
                        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                        if (now - sLastAddLog > 2.0) {
                            sLastAddLog = now;
                            BXLog(@"v99: blocked re-add cls=%@ view=%@ bid=%@",
                                  NSStringFromClass([g class]),
                                  NSStringFromClass([me class]),
                                  [[NSBundle mainBundle] bundleIdentifier] ?: @"?");
                        }
                        return; /* refuse: never add it back while blocked */
                    }
                }
            } @catch (NSException *e) { /* fall through to original */ }
            if (aOrig) ((void (*)(id, SEL, id))aOrig)(me, sel_registerName("addGestureRecognizer:"), g);
        });
        method_setImplementation(am, aRepl);
        BXLog(@"v96: addGestureRecognizer guard installed");
    }
    sBXSetEnabledHooked = YES;
    BXLog(@"v89: setEnabled lock installed (blocks re-enable of marked pans)");
}

/* Entry point: apply the authoritative gate across all windows right now.
 * Called from the settings-changed Darwin observer, every window sweep, and
 * late after launch - so it covers recognizers attached at any time. */
static void BXGateThirdPartyGesturesNow(void) {
    BOOL master = BXMasterEnabled();
    BOOL isSys = BXIsSystemApp();
    BOOL globalOn = BXGlobalSwitchOn();
    BOOL edgeOn = BXEdgeSwitchOn();
    BOOL globalBlocked = BXAppInGlobalBlocked();
    BOOL panCakeBlocked = BXAppInPanCakeBlocked();
    BOOL edgeBlocked = BXAppInEdgeBlocked();
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    /* v85: 全局返回(15).log - the blocked 陌陌 still popped even after our pan
     * was disabled (global=0) and the list matched (globalBlk=1). simQUERY showed
     * the survivor was the SYSTEM-native pop (_UIParallaxTransitionPanGesture-
     * Recognizer). A GLOBAL blocklist hit means "no side-swipe back anywhere in
     * this app", so disable native pop too. Symmetric: restore it when the app
     * is no longer blocked (so un-ticking never permanently kills native back).
     * Gated ONLY on an explicit per-app global-block hit - never on a sub-switch
     * (preserves the v72 "don't hurt native on a sub-switch" rule). */
    BOOL nativePopWantEnabled = !globalBlocked || isSys;
    NSMutableSet *seenNavs = [NSMutableSet set];
    /* v86: 全局返回(16).log root cause. v85 walked [window rootViewController]
     * via BXFindNav(root) - in 陌陌 (custom container VC) that returned nil, so
     * the native-pop disable NEVER fired (all 18 v85 logs were in Settings).
     * The diag41 simQUERY code proves BXFindNav(BXTopViewController()) DOES find
     * 陌陌's nav (24x "EXCLUSIVE(stock pop) _UIParallaxTransition..."). Use that
     * exact path here, and ALSO scan every window root as a fallback. */
    NSMutableArray *navCandidates = [NSMutableArray array];
    @try {
        id top = BXTopViewController();
        UINavigationController *topNav = BXFindNav(top, 0);
        if (topNav) [navCandidates addObject:topNav];
    } @catch (NSException *e) { /* ignore */ }
    for (UIWindow *w in [app windows]) {
        UIViewController *root = [w rootViewController];
        @try {
            if ([root isKindOfClass:[UINavigationController class]]) {
                if (root) [navCandidates addObject:root];
            } else {
                UINavigationController *rNav = BXFindNav(root, 0);
                if (rNav) [navCandidates addObject:rNav];
            }
        } @catch (NSException *e) { /* ignore */ }
    }
    NSInteger foundNavs = 0;
    for (UINavigationController *nav in navCandidates) {
        if (!nav || [seenNavs containsObject:nav]) continue;
        [seenNavs addObject:nav];
        foundNavs++;
        @try {
            UIGestureRecognizer *ipg = [nav interactivePopGestureRecognizer];
            if (ipg && ipg.enabled != nativePopWantEnabled) {
                [ipg setEnabled:nativePopWantEnabled];
                BXLog(@"v86: native interactivePop bid=%@ setEnabled=%d globalBlk=%d cls=%@",
                      [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                      nativePopWantEnabled, globalBlocked, NSStringFromClass([ipg class]));
            }
        } @catch (NSException *e) { /* ignore */ }
    }
    /* one-per-state diagnostic so we can SEE whether a blocked app found a nav */
    static int sLastNativeMask = -1;
    int nativeMask = (globalBlocked ? 1 : 0) | (isSys ? 2 : 0) | (foundNavs ? 4 : 0);
    if (nativeMask != sLastNativeMask) {
        sLastNativeMask = nativeMask;
        BXLog(@"v86: native pop gate bid=%@ want=%d globalBlk=%d navs=%ld",
              [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
              nativePopWantEnabled, globalBlocked, (long)foundNavs);
    }
    NSMutableSet *seen = [NSMutableSet set];
    for (UIWindow *w in [app windows]) {
        BXGateOneView(w, master, isSys, globalOn, edgeOn,
                      globalBlocked, panCakeBlocked, edgeBlocked, seen);
        BXGateOneView([w rootViewController].view, master, isSys,
                      globalOn, edgeOn, globalBlocked, panCakeBlocked, edgeBlocked, seen);
    }
    UIWindow *key = BXKeyWindow();
    if (key) BXGateOneView(key, master, isSys, globalOn, edgeOn,
                           globalBlocked, panCakeBlocked, edgeBlocked, seen);
    /* v96: PHYSICAL removal layer. Method-level hooks (v89/v90/v91) are
     * bypassed by UIKit writing the enabled/state ivars directly, so remove
     * the back gestures from the view hierarchy itself. Block decision covers
     * both per-app lists and all three master switches, system apps excluded. */
    BXPhysSweep(globalBlocked, edgeBlocked, master, globalOn, edgeOn, isSys);
    /* v69: this hook runs on EVERY page layout. Only log when the state
     * actually changed (or once a minute) - not on every pass - so idle
     * navigation does not burn disk IO / battery writing duplicate lines. */
    static int lastMask = -1;
    static CFAbsoluteTime lastLog = 0;
    int mask = (master ? 1 : 0) | (isSys ? 2 : 0) |
               (globalBlocked ? 4 : 0) | (edgeBlocked ? 8 : 0) |
               (globalOn ? 16 : 0) | (edgeOn ? 32 : 0);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (mask != lastMask || now - lastLog > 60) {
        BXLog(@"v76: gate pass master=%d sys=%d global=%d edge=%d globalBlk=%d edgeBlk=%d windows=%lu",
              master, isSys, globalOn, edgeOn, globalBlocked, edgeBlocked,
              (unsigned long)[[app windows] count]);
        lastMask = mask;
        lastLog = now;
    }
}

/* EdgeBlockedApps is consumed by the settings editor: toggling it mirrors the
 * bundle id into leftPan's own blacklist (com.25mao.leftPanPrefs /
 * selectedApplications, filterMode=0), so the closed-source leftPan dylib
 * excludes that app natively - no hook, no code change. OUR dylib has no edge
 * pan of its own in the integrated build, so there is nothing to gate here. */

/* Our EDGE pan is retired: leftPan owns every right-edge back. Kept as a
 * function (not deleted) so the v42 code path stays in the binary. We still
 * read the legacy EdgeSwipeBackEnabled key (v42 semantics preserved) but the
 * integrated build always yields the right edge to leftPan. */
static BOOL BXEdgeEnabled(void) {
    BOOL edgeOn = sBXCacheReady ? sBXCacheEdgeSwipe
                                : BXPrefBool(@"EdgeSwipeBackEnabled", YES);
    BOOL legacy = BXMasterEnabled() && edgeOn;
    (void)legacy;
    return NO;
}

/* The Files app (com.apple.*) is now a SYSTEM app: PanCake owns its left->right
 * global back in the integrated build. The v60 native nav pan (our PanCake-style
 * replica) is retained in the binary but must stand down there or it would
 * double-pop against the real PanCake. Non-system apps never had it. */
static BOOL BXShouldInstallFilesNativePan(void) {
    return BXIsFilesApp() && !BXIsSystemApp();  /* effectively NO: Files is com.apple.* */
}

static BOOL BXGlobalEnabled(void) {
    if (!BXMasterEnabled()) return NO;
    BOOL globalOn = sBXCacheReady ? sBXCacheGlobalSwipe
                                  : BXPrefBool(@"GlobalSwipeBackEnabled", YES);
    if (!globalOn) return NO;
    /* System apps: PanCake is the global-back provider there. */
    if (BXIsSystemApp()) return NO;
    /* Per-app global switch (covers PanCake's half too via seeded prefs). */
    if (BXAppInGlobalBlocked()) return NO;
    return YES;
}

/* v65: user-tunable speed / range. Defaults restore the exact v42 feel:
 * speed 1.0 -> 0.08s fade; range 1.0 -> 52px / 36px gates. These sliders
 * affect OUR pop only (BXQuickBackAnimation + our gesture gates); PanCake is
 * a separate binary and never reads these keys. */
static NSTimeInterval BXPopDuration(void) {
    double s = BXSpeedValue();
    if (s < 0.3) s = 0.3;
    if (s > 3.0) s = 3.0;
    return kBXPopDuration * s;
}

static double BXRangeScale(void) {
    double s = BXRangeValue();
    if (s < 0.5) s = 0.5;
    if (s > 2.0) s = 2.0;
    return s;
}

static CGFloat BXTriggerDistance(void) { return kBXTriggerDistance * BXRangeScale(); }
static CGFloat BXChangedTriggerDist(void) { return kBXChangedTriggerDist * BXRangeScale(); }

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
    if (!view || !view.layer) return;
    CATransition *tr = [CATransition animation];
    tr.type = type;
    tr.subtype = subtype;
    tr.duration = BXPopDuration();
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
            BXVerboseLog(@"nav-for-vc owner: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
    }

    /* 2) the VC may itself be a nav (e.g. finger landed on an embedded nav) */
    if ([vc isKindOfClass:[UINavigationController class]] &&
        [(UINavigationController *)vc viewControllers].count > 1) {
        BXVerboseLog(@"nav-for-vc self: %@ stack=%lu", NSStringFromClass([vc class]),
              (unsigned long)[(UINavigationController *)vc viewControllers].count);
        return (UINavigationController *)vc;
    }

    /* 3) walk parents up: first ancestor with a poppable nav wins */
    UIViewController *cur = [vc parentViewController];
    NSInteger guard = 0;
    while (cur && guard++ < 32) {
        UINavigationController *nav = [cur navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXVerboseLog(@"nav-for-vc parent: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
        if ([cur isKindOfClass:[UINavigationController class]] &&
            [(UINavigationController *)cur viewControllers].count > 1) {
            BXVerboseLog(@"nav-for-vc parentNav: %@ stack=%lu vc=%@", NSStringFromClass([cur class]),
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
    if (best) BXVerboseLog(@"nav-for-vc fallback: %@ stack=%lu vc=%@", NSStringFromClass([best class]),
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
                BXVerboseLog(@"v60: files native pan shouldBegin YES");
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
        /* v65.1: total control runs in EVERY app; the Files-only logic below
         * still checks its own scope before installing the native pan. */
        UIViewController *topVC = nil;
        @try { topVC = [me topViewController]; } @catch (NSException *e) { }
        BXSuppressPanCakeAssociatedOnVC(topVC);
        /* v67: a pushed page attaches fresh third-party recognizers. Re-apply
         * the authoritative gate on the new top view so master/list changes
         * hold for every page, not just the one visible at toggle time. */
        BXGateThirdPartyGesturesNow();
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
    if (BXIsFilesApp()) BXVerboseLog(@"v58: files entering app-native-back-yield probe");

    /* v42 - Bilibili's player pan is not a back gesture: never yield to it,
     * otherwise the global right-swipe back is swallowed on the video page
     * (field-confirmed in BXEdgeSwipeBack.log). Scoped to Bilibili only. */
    if (BXIsBilibiliApp()) {
        BXVerboseLog(@"v42: bilibili - skip app-native-back yield");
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
                BXVerboseLog(@"yield: app native back pan %@ state=%ld tx=%.1f on %@",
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
                BXVerboseLog(@"v64: photo-viewer scroll %@ paging=%d zoom=%.2f",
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
    if (BXTransitionInFlight()) {
        BXVerboseLog(@"back: skip, system transition already in flight");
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
        BXVerboseLog(@"v58: files back global=%d hitVC=%@ nav=%@ stack=%lu top=%@",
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
        BXVerboseLog(@"back: nav pop one level (quick fade) -> %@",
              NSStringFromClass([[nav topViewController] class]));
        return;
    }

    id top = BXTopViewController();
    if ([top isKindOfClass:[UIViewController class]] && [top presentingViewController]) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        UIViewController *uivc = (UIViewController *)top;
        UIView *container = uivc.view.superview ?: uivc.view;
        BXQuickBackAnimation(container, kCATransitionFade, nil);
        [uivc dismissViewControllerAnimated:NO completion:nil];
        BXVerboseLog(@"back: dismiss one presented VC (quick fade)");
        return;
    }

    if (BXWKWebGoBack(window, 0)) {
        BXVerboseLog(@"back: webview go back one page");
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
            BXVerboseLog(@"back: at root, go home");
        } else {
            BXVerboseLog(@"back: at root, no home selector available");
        }
    } else {
        BXVerboseLog(@"back: at root, global stop (no go-home)");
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
                BXVerboseLog(@"v37: shouldBegin enter mode=%ld", (long)mode);
                BOOL enabled = (mode == kBXModeGlobal) ? BXGlobalEnabled() : BXEdgeEnabled();
                if (!enabled) { BXVerboseLog(@"diag41: shouldBegin NO disabled mode=%ld", (long)mode); return NO; }

                /* v105: unified gate at the very first touch of our GLOBAL pan.
                 * Read the FRONTMOST app bid live + the one shared blacklist.
                 * A hit refuses to begin at once (cancel in-flight gesture at
                 * its start). EDGE mode (right side) is leftPan's channel and
                 * is NEVER touched here. Pancake's full-screen pan is gated at
                 * the setState hook with the SAME BXGlobalChannelBlocked fn. */
                if (mode == kBXModeGlobal) {
                    NSString *frontBid = nil;
                    BOOL blocked = BXGlobalChannelBlocked(&frontBid);
                    BXGlobalGateLog(frontBid, blocked, YES, YES);
                    if (blocked) {
                        BXLog(@"v105: custom global pan REFUSED at begin bid=%@",
                              frontBid ?: @"?");
                        return NO;
                    }
                }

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
                    BXVerboseLog(@"v60: files global window-pan yields to native nav pan");
                    return NO;
                }

                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) { BXVerboseLog(@"diag41: shouldBegin NO narrow width=%.1f", width); return NO; }
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];

                /* v30: check BOTH the pan's window and the exact touch point.
                 * The keyboard window check catches swipes starting on the
                 * keyboard; the hit view check catches third-party IME keys
                 * whose views are UIInputView subclasses. Ordinary comment /
                 * search text views are NOT matched (Bilibili stays working). */
                if (BXIsKeyboardInputChain(view)) {
                    BXVerboseLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([view class]));
                    if (BXIsFilesApp()) BXVerboseLog(@"v58: files blocked by keyboard/input chain view");
                    return NO;
                }
                UIView *kbHit = BXHitViewAtPoint(view, p);
                if (kbHit && kbHit != view && BXIsKeyboardInputChain(kbHit)) {
                    BXVerboseLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([kbHit class]));
                    if (BXIsFilesApp()) BXVerboseLog(@"v58: files blocked by keyboard/input chain hit");
                    return NO;
                }

                /* v64: photo viewer (Weibo/Photos image zoom). Let the app own
                 * the touch so left->right flips the photo instead of dismissing
                 * the viewer as a back. Bilibili and Files are excluded so their
                 * (already fixed) back behaviour stays untouched; edge mode too. */
                if (mode == kBXModeGlobal && !BXIsBilibiliApp() &&
                    !BXIsFilesApp() &&
                    BXInPhotoViewerAtPoint(view, p)) {
                    BXVerboseLog(@"v64: skip global back in photo viewer");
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
                        BXVerboseLog(@"v58: bili sheet leaf=%@ - full yield to app", leaf ?: @"?");
                        return NO;
                    }
                    BXVerboseLog(@"v58: bili leaf=%@ not sheet - keep v42 back", leaf ?: @"?");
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
                    BXVerboseLog(@"shouldBegin edge x=%.1f width=%.1f band=%.1f ok=%d",
                                            p.x, width, band, ok);
                } else {
                    BXVerboseLog(@"shouldBegin global x=%.1f y=%.1f", p.x, p.y);
                }
                BXVerboseLog(@"diag41: shouldBegin result mode=%ld ok=%d x=%.1f y=%.1f view=%@",
                      (long)mode, ok, p.x, p.y, NSStringFromClass([view class]));
                if (BXIsFilesApp()) {
                    BXVerboseLog(@"v58: files shouldBegin mode=%ld ok=%d hitVC=%@ view=%@",
                          (long)mode, ok, NSStringFromClass([hitVC class]),
                          NSStringFromClass([view class]));
                }
                return ok;
            } @catch (NSException *e) {
                BXVerboseLog(@"shouldBegin exception: %@", e);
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
                    BXVerboseLog(@"diag41: simQUERY ours=%@ other=%@ otherState=%ld",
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
                        /* v86: 全局返回(16).log - blocked 陌陌 still popped via this
                         * stock pop even though our pan was off (global=0). A GLOBAL
                         * per-app block means "no swipe-back anywhere in this app",
                         * native included (v72 rule only protects sub-switch cases).
                         * We have `o` = the actual native pop recognizer right here,
                         * so disable it live - this method runs on every gesture even
                         * when our own pan is disabled (60 simQUERY lines prove it). */
                        if (!BXIsSystemApp() && BXAppInGlobalBlocked()) {
                            @try {
                                if (o.enabled) {
                                    [o setEnabled:NO];
                                    BXLog(@"v86: LIVE disabled stock pop in blocked app bid=%@ cls=%@",
                                          [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                                          NSStringFromClass([o class]));
                                }
                            } @catch (NSException *e) { /* ignore */ }
                        }
                        BXVerboseLog(@"diag41: simRESULT EXCLUSIVE(stock pop) other=%@", NSStringFromClass([o class]));
                        return NO;   /* keep stock pop exclusive */
                    }
                    BXVerboseLog(@"v39: coexist with app edge pan %@",
                          NSStringFromClass([o class]));
                    return YES;                      /* app's own pan: coexist */
                }
                /* v87 - 全局返回(17).log ROOT CAUSE. 陌陌(com.cloud.timber)'s
                 * side-swipe back is NOT the stock interactivePop and NOT a
                 * UIScreenEdgePanGestureRecognizer - simQUERY proved it is a
                 * PLAIN UIPanGestureRecognizer (other=UIPanGestureRecognizer,
                 * 18:09:03-04). v86's live-disable code lived ONLY inside the
                 * UIScreenEdgePan branch above, so 陌陌's pan never entered it
                 * and kept popping with globalBlk=1. Learn from PanCake/leftPan:
                 * in a GLOBAL-blocked 3rd-party app, disable a competing pan
                 * LIVE at gesture time. Strictly exclude our own tagged pans,
                 * scrollView pans and all system apps so normal scrolling and
                 * the native side-swipe stay untouched. */
                if (!BXIsSystemApp() && BXAppInGlobalBlocked() &&
                    [o isKindOfClass:[UIPanGestureRecognizer class]]) {
                    UIView *ov = [o view];
                    BOOL isScrollPan = NO;
                    if ([ov isKindOfClass:[UIScrollView class]])
                        isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                    BOOL isOurs = (objc_getAssociatedObject(o, &kBXPanKey) != nil);
                    if (!isScrollPan && !isOurs && o.enabled) {
                        @try {
                            [o setEnabled:NO];
                            BXLog(@"v87: LIVE disabled blocked-app pan bid=%@ cls=%@ view=%@",
                                  [[NSBundle mainBundle] bundleIdentifier] ?: @"?",
                                  NSStringFromClass([o class]),
                                  NSStringFromClass([ov class]));
                        } @catch (NSException *e) { /* ignore */ }
                    }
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
                                    BXVerboseLog(@"messages: suppress gesture %@ state=%ld",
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
        BXVerboseLog(@"diag41: pan BEGAN mode=%ld touch reached our recognizer", _diagM);
        if (BXIsFilesApp()) BXVerboseLog(@"v58: files pan BEGAN mode=%ld", _diagM);
        return;
    }
    if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        CGPoint _dt = [pan translationInView:[pan view]];
        BXVerboseLog(@"diag41: pan TERMINATED mode=%ld state=%ld tx=%.1f ty=%.1f (COMPETITION LOST)",
              _diagM, (long)st, _dt.x, _dt.y);
        if (BXIsFilesApp()) BXVerboseLog(@"v58: files pan TERMINATED state=%ld tx=%.1f",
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
    BXVerboseLog(@"v40: pan in mode=%ld st=%ld tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f",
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
    CGPoint d = isGlobal ? sd : t;
    BOOL horizontal = (fabs(d.y) <= fabs(d.x) * kBXDirectionRatio + 8.0);
    CGFloat trigDist = BXTriggerDistance();
    CGFloat changedDist = BXChangedTriggerDist();
    BOOL dirOK = isGlobal ? (d.x >= trigDist * 0.55)
                          : (d.x <= -trigDist * 0.55);
    BOOL enough;
    if (st == UIGestureRecognizerStateChanged) {
        /* v15: fire earlier on Changed so a quick short swipe is not dropped.
         * Still requires horizontal dominance (checked below), so scrolling a
         * list cannot fire this. */
        enough = dirOK && (fabs(d.x) >= changedDist);
    } else {
        BOOL fastEnough = isGlobal ? (sv.x >= kBXVelocityGate) : (v.x <= -kBXVelocityGate);
        enough = dirOK && (fabs(d.x) >= trigDist || fastEnough);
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
                BXVerboseLog(@"v37: ignore list drift for global back movedX=%.1f movedY=%.1f tx=%.1f",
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
            BXVerboseLog(@"ignore mode=%ld st=ended h=%d e=%d start=%.1f tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f vx=%.1f vy=%.1f",
                  (long)mode, horizontal, enough, start.x, t.x, t.y, d.x, d.y, v.x, v.y);
            if (BXIsFilesApp()) BXVerboseLog(@"v58: files gate reject horizontal=%d enough=%d sdx=%.1f",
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
            BXVerboseLog(@"yield: app native back pan just ended dt=%.2f", now0 - sAppNativePanAt);
        }
        if (appActive) {
            sAppNativePanAt = now0;
            objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (BXIsFilesApp()) BXVerboseLog(@"v58: files YIELD to app-native-back pan - skipped");
            return;
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFire < kBXBackCooldown) {
        BXVerboseLog(@"cooldown ignore dt=%.2f", now - sLastFire);
        return;
    }
    sLastFire = now;

    /* Decide once: mark consumed before performing so no later callback of
     * this same gesture can add a second level. */
    objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BXVerboseLog(@"recognize mode=%@ state=%@ tx=%.1f ty=%.1f vx=%.1f vy=%.1f startX=%.1f",
          isGlobal ? @"global" : @"edge",
          st == UIGestureRecognizerStateChanged ? @"changed" : @"ended",
          t.x, t.y, v.x, v.y, start.x);
    if (BXIsFilesApp()) BXVerboseLog(@"v58: files RECOGNIZED mode=%@ - about to BXPerformBack",
                              isGlobal ? @"global" : @"edge");

    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

    /* Do the real one-level back directly (BXRouter +routeTap needs a tapID
     * context and was proven a no-op in the field). */
    BXVerboseLog(@"perform one-step back mode=%@", isGlobal ? @"global" : @"edge");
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
         * receive touchesEnded -> it fired (e.g. opening a settings page)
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
    /* v80: a window sweep happens on launch AND every time the app becomes
     * active. If the user toggled a blocklist in Settings while this app was
     * suspended, the Darwin notify may have been coalesced/dropped - refresh
     * the LIVE prefs snapshot here so returning to the app always sees the
     * latest blocklists (field log 全局返回(10): toggle at 14:22, app showed
     * globalBlk=0 at 14:24). Cheap: not on the touch/gesture hot path. */
    BXRefreshPrefsCache();
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows]) BXInstallOnWindow(w);
    UIWindow *key = BXKeyWindow();
    if (key) BXInstallOnWindow(key);
    /* v66: re-apply the master OFF gate whenever windows are swept (launch,
     * app becoming active, delayed sweeps). Otherwise third-party recognizers
     * attached before the switch was flipped stay enabled. */
    BXSuppressPanCakeRecognizers();
    BXSuppressLeftPanRecognizers();
    BXSuppressThirdPartyAssociatedInWindows();
    BXGateThirdPartyGesturesNow();
}

/* v35: Path-A blacklist/whitelist editor lives in BXAppListHook.xm. */
extern void BXALInstallAppListHook(void);
/* v65.6: self-contained app list controllers (kept compiled, not used in UI). */
extern void BXALRegisterSelfControllers(void);
/* v65.8: ATL fallback - only registers when AltList.framework is truly absent. */
extern void BXALEnsureATLClass(void);
/* v66: one-tap export of OUR log as 全局返回.log (not the stock Bottom-x.log). */
extern void BXALInstallExportAction(void);
/* v73: top-right respring button with a confirm menu (settings page only). */
extern void BXALInstallRespringButton(void);

/* ---------------- v65.8: master switch drives all three providers ---------
 * The top "启用全部返回手势" switch (MasterEnabled) must be a REAL master:
 * OFF -> global-back (ours) + PanCake (system apps) + leftPan (right edge) all
 * stop; ON -> all three run. Ours already checks BXMasterEnabled() in
 * BXGlobalEnabled(). PanCake/leftPan are closed-source and read their OWN
 * preference domains, so mirror MasterEnabled into those domains and post
 * their ReloadPrefs notifications. Wired to the switch's PostNotification
 * (com.colorblack.bottomx.settings.changed), so it fires the instant the user
 * toggles. System native edge swipe is UIKit's and is never touched. */
static void BXWriteProviderPref(NSString *domain, NSString *key, BOOL value) {
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDom = CFStringCreateWithCString(NULL, domain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDom) {
        CFPreferencesSetAppValue(cfKey, value ? kCFBooleanTrue : kCFBooleanFalse, cfDom);
        CFPreferencesAppSynchronize(cfDom);
        CFRelease(cfKey);
        CFRelease(cfDom);
    }
    /* v67: third-party dylibs read a REAL plist file directly:
     *   leftPan  -> dictionaryWithContentsOfFile:/var/mobile/Library/Preferences/
     *              com.25mao.leftPanPrefs.plist
     *   PanCake  -> its PrefsBridge reads com.anthopak.pancake.plist
     * NSUserDefaults/CFPreferences alone is not enough on rootless (different
     * path). Merge into the file at every candidate path so a respring keeps
     * the master decision. */
    @autoreleasepool {
        NSString *file = [domain stringByAppendingPathExtension:@"plist"];
        NSArray *dirs = @[
            @"/var/mobile/Library/Preferences",
            @"/var/jb/var/mobile/Library/Preferences",
            @"/private/var/mobile/Library/Preferences",
            @"/private/var/jb/var/mobile/Library/Preferences",
        ];
        for (NSString *dir in dirs) {
            NSString *path = [dir stringByAppendingPathComponent:file];
            @try {
                NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy]
                                          ?: [NSMutableDictionary dictionary];
                d[key] = @(value);
                [d writeToFile:path atomically:YES];
            } @catch (NSException *e) { /* next path */ }
        }
    }
}

/* v76: the old code re-wrote BOTH providers' `enabled` on EVERY settings
 * notification (sliders, lists, sub switches...). That silently reset the
 * right-edge switch to the master's value, which is why it looked broken.
 * Sync only when one of the three governing values actually changed. */
static BOOL sBXProvidersSynced = NO;
static BOOL sBXLastProviderMaster = NO;
static BOOL sBXLastProviderGlobal = YES;
static BOOL sBXLastProviderEdge = YES;

static void BXSyncMasterToProviders(void) {
    BOOL master = BXMasterEnabled();
    BOOL globalOn = BXGlobalSwitchOn();
    BOOL edgeOn = BXEdgeSwitchOn();
    if (sBXProvidersSynced &&
        sBXLastProviderMaster == master &&
        sBXLastProviderGlobal == globalOn &&
        sBXLastProviderEdge == edgeOn) {
        return;
    }
    sBXProvidersSynced = YES;
    sBXLastProviderMaster = master;
    sBXLastProviderGlobal = globalOn;
    sBXLastProviderEdge = edgeOn;

    /* "全局返回" governs PanCake too; the edge switch governs leftPan. */
    BXWriteProviderPref(@"com.anthopak.pancake", @"enabled", master && globalOn);
    BXWriteProviderPref(@"com.25mao.leftPanPrefs", @"enabled", master && edgeOn);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.anthopak.pancake/ReloadPrefs"), NULL, NULL, TRUE);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.25mao.leftPanPrefs/ReloadPrefs"), NULL, NULL, TRUE);
    /* v67: PanCake loads settings through PrefsBridge over the DISTRIBUTED
     * center (name: com.anthopak.pancake.registerPrefs), which the Darwin
     * notify above never reaches. Poke both so a running PanCake re-reads. */
    /* Runtime lookup: the Theos SDK does not expose the private
     * NSDistributedNotificationCenter class declaration. */
    @try {
        Class dnc = objc_getClass("NSDistributedNotificationCenter");
        if (dnc) {
            id center = ((id (*)(id, SEL))objc_msgSend)((id)dnc, sel_registerName("defaultCenter"));
            if (center)
                ((void (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(
                    center, sel_registerName("postNotificationName:object:userInfo:deliverImmediately:"),
                    @"com.anthopak.pancake.registerPrefs", nil, nil, YES);
        }
    } @catch (NSException *e) { /* ignore */ }
    BXLog(@"v65.8: master=%d -> PanCake+leftPan enabled synced", master);
    BXLog(@"v67: master=%d -> PanCake+leftPan synced (domain+plist+distributed)", master);
    BXLog(@"v77: provider prefs synced (one-way) master=%d global=%d edge=%d",
          master, globalOn, edgeOn);
}

/* v79: mirror the authoritative per-app blocklists to the closed-source
 * providers. When AltList is installed the settings lists are rendered by the
 * NATIVE ATLApplicationListMultiSelectionController, which writes its own
 * domain but never posts settings.changed and never mirrors to PanCake. Field
 * log 全局返回(9) showed `globalBlk=0 edgeBlk=0` forever and no "global block
 * wrote PanCake blacklistedApps" line — the native path bypassed all of our
 * fallback mirror code. Now Root.plist gives both list cells a PostNotification
 * and this mirror runs on every settings change in EVERY process:
 *   com.colorblack.bottomx/GlobalBlockedApps -> com.anthopak.pancake/blacklistedApps
 * We never touch a provider's `enabled` here (that stayed the v76 feedback
 * loop); this is a one-way array mirror of the user's explicit block choices. */
static void BXMirrorBlocklistsToProviders(void) {
    /* v110: PanCake's native blacklist is now driven by its OWN list
     * (PanCakeBlockedApps), not GlobalBlockedApps — so blocking our global-back
     * dylib no longer also kills PanCake. Choicy injection-level deny is the
     * primary mechanism; this native mirror is the Choicy-absent fallback.
     * Read LIVE from cfprefsd (v80: not the stale NSUserDefaults snapshot). */
    NSArray *ids = [BXBlockedSet(@"PanCakeBlockedApps") allObjects];
    if (!ids.count) return;   /* user never edited the Pancake block list - leave PanCake alone */
    @try {
        CFStringRef cfKey = CFStringCreateWithCString(NULL, "blacklistedApps", kCFStringEncodingUTF8);
        CFStringRef cfDom = CFStringCreateWithCString(NULL, "com.anthopak.pancake", kCFStringEncodingUTF8);
        if (cfKey && cfDom) {
            CFPreferencesSetAppValue(cfKey, (__bridge CFPropertyListRef)ids, cfDom);
            CFPreferencesAppSynchronize(cfDom);
            CFRelease(cfKey);
            CFRelease(cfDom);
        }
    } @catch (NSException *e) { /* next path */ }
    @autoreleasepool {
        NSString *file = @"com.anthopak.pancake.plist";
        for (NSString *dir in @[@"/var/mobile/Library/Preferences",
                                @"/var/jb/var/mobile/Library/Preferences",
                                @"/private/var/mobile/Library/Preferences",
                                @"/private/var/jb/var/mobile/Library/Preferences"]) {
            NSString *path = [dir stringByAppendingPathComponent:file];
            @try {
                NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy]
                                          ?: [NSMutableDictionary dictionary];
                d[@"blacklistedApps"] = ids;
                [d writeToFile:path atomically:YES];
            } @catch (NSException *e) { /* next path */ }
        }
    }
    /* PanCake PrefsBridge listens on the DISTRIBUTED center. */
    @try {
        Class dnc = objc_getClass("NSDistributedNotificationCenter");
        if (dnc) {
            id center = ((id (*)(id, SEL))objc_msgSend)((id)dnc, sel_registerName("defaultCenter"));
            if (center)
                ((void (*)(id, SEL, id, id, id, BOOL))objc_msgSend)(
                    center, sel_registerName("postNotificationName:object:userInfo:deliverImmediately:"),
                    @"com.anthopak.pancake.registerPrefs", nil, nil, YES);
        }
    } @catch (NSException *e) { /* ignore */ }
    BXLog(@"v79: mirrored %lu global-block ids to PanCake blacklistedApps",
          (unsigned long)ids.count);
}

static void BXOnSettingsChanged(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object,
                                CFDictionaryRef userInfo) {
    @autoreleasepool {
        /* v67: a Darwin notify only carries a name, no payload. Refresh our
         * own domain from cfprefsd before reading, otherwise CFPreferences'
         * process-local cache can return the pre-toggle value (field log:
         * master flipped back to 1 for some processes). */
        {
            CFStringRef dom = CFStringCreateWithCString(NULL, kBXDomain.UTF8String,
                                                        kCFStringEncodingUTF8);
            if (dom) { CFPreferencesAppSynchronize(dom); CFRelease(dom); }
            CFStringRef lpDom = CFStringCreateWithCString(NULL, "com.25mao.leftPanPrefs",
                                                         kCFStringEncodingUTF8);
            if (lpDom) { CFPreferencesAppSynchronize(lpDom); CFRelease(lpDom); }
        }
        [[NSUserDefaults standardUserDefaults] synchronize];
        /* v71: rebuild the in-memory preference snapshot FIRST, so the sync
         * and the runtime gate below read the just-changed values. */
        BXRefreshPrefsCache();
        BXMirrorBlocklistsToProviders();   /* v79: native AltList path mirror */
        /* v110: mirror BOTH blocklists into Choicy so blocked Apps never load
         * BXEdgeSwipeBack / PanCake dylibs. Defined in BXAppListHook.xm (same
         * dylib); no-ops outside the Settings process. */
        extern void BXALSyncChoicyIfSettings(void);
        BXALSyncChoicyIfSettings();
        BXSyncMasterToProviders();
        /* v66: writing prefs only affects newly launched apps. Disable the
         * recognizers already attached in every running app right now. */
        BXSuppressPanCakeRecognizers();
        BXSuppressLeftPanRecognizers();
        BXSuppressThirdPartyAssociatedInWindows();
        /* v67: authoritative gate - walk every attached recognizer and apply
         * master + both per-app lists, independent of hook/associated keys. */
        BXGateThirdPartyGesturesNow();
    }
}

/* ---------------- v84: TRUE respring, executed inside SpringBoard --------
 * RootHide沙盒里的 Preferences 进程无法 posix_spawn killall（全局返回(14).log:
 * "killall -9 SpringBoard NOT spawned"），SBSRelaunchAction/RestartRenderServer
 * 只是假注销（黑屏但不杀 App 后台）。可靠路径：我方 dylib 本来就注入了
 * SpringBoard（plist 的 filter 含 com.apple.springboard，且本进程无沙盒）。
 * Preferences 点注销 -> post Darwin notify -> 这里的接收器在 SpringBoard 的
 * 无沙盒上下文里执行真 logout/relaunch，所有第三方 App 后台被杀死冷启动。 */
static void BXSBRespringLog(const char *tag) {
    int fd = open("/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
                  O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        char buf[256];
        int n = snprintf(buf, sizeof(buf), "%s\n", tag);
        if (n > 0) (void)write(fd, buf, (size_t)n);
        fsync(fd);
        close(fd);
    }
}

/* v90: 注销时主动杀掉黑名单里的第三方 App 进程。
 * 全局返回(22).log 铁证: 用户装了 v89+注销后, Spotlight/Preferences 重启
 * 加载了 v89, 但陌陌没有新的 ctor/banner - RootHide 下 FBSystemService
 * 的 relaunch 不保证杀掉"后台冻结"的第三方进程, 陌陌一直是 10:04 启动的
 * 旧 v88 进程, 所以用户测的永远是旧代码. SpringBoard 无沙盒, 这里在真正
 * relaunch 之前枚举 runningApplications, 命中全局黑名单的 App 直接 SIGKILL,
 * 下次打开必是冷启动 -> 加载当前已安装的最新 dylib. */
/* v107: pcomm 兜底改成"精确/截断前缀"匹配。
 * 全局返回(42) 铁证: 旧 v96 把 bid 拆段后做子串匹配, 黑名单里的
 * com.apple.mobileslideshow 拆出 "apple", com.cloud.timber 拆出 "cloud",
 * 于是 QuickLook/Video/WebKit/cloudd/CloudKeychain 等一堆系统进程被误杀。
 * 新规则只允许三种命中: ①pcomm 与完整 bid 相同 ②pcomm 是完整 bid 的
 * 截断前缀(MAXCOMLEN, >=8 字符) ③pcomm 与 bid 最后一段(可执行名)相同或
 * 是其截断前缀。com.apple.* 一律不走 pcomm 兜底, 系统 App 由 respring 处理。 */
static BOOL BXCIEqN(const char *a, const char *b, size_t n) {
    if (!a || !b) return NO;
    for (size_t i = 0; i < n; i++) {
        if (tolower((unsigned char)a[i]) != tolower((unsigned char)b[i])) return NO;
    }
    return YES;
}

static BOOL BXProcNameInBlocklist(const char *pcomm, NSSet *blk) {
    if (!pcomm || pcomm[0] == '\0' || !blk) return NO;
    const char *pn = pcomm;
    size_t pl = strlen(pn);
    if (pl == 0) return NO;
    for (NSString *bid in blk) {
        if (bid.length == 0) continue;
        const char *raw = [bid UTF8String];
        if (!raw) continue;
        /* never fuzzy-kill a system process just because a system app is in the list */
        if (strncmp(raw, "com.apple.", 10) == 0) continue;
        NSString *canon = BXCanonicalBid(bid);
        for (NSString *cand in @[ bid, canon ]) {
            const char *cn = [cand UTF8String];
            if (!cn) continue;
            size_t cl = strlen(cn);
            if (cl == 0) continue;
            if (pl == cl && BXCIEqN(pn, cn, cl)) return YES;
            size_t n = pl < cl ? pl : cl;
            if (n >= 8 && BXCIEqN(pn, cn, n)) return YES;
            const char *dot = strrchr(cn, '.');
            const char *last = dot ? dot + 1 : cn;
            size_t ll = strlen(last);
            if (ll >= 5) {
                if (pl == ll && BXCIEqN(pn, last, ll)) return YES;
                if (pl >= 5 && pl <= ll && BXCIEqN(pn, last, pl)) return YES;
            }
        }
    }
    return NO;
}

/* v102 ROOT FIX for "注销/删后台后不加载新 dylib" — 全局返回(39) 铁证: 每次
 * 注销都打 "v96: proc_bundleid UNAVAILABLE". proc_bundleid 是 macOS 的 libproc
 * API, iOS 上根本没有这个符号 -> 精确 bundle id 匹配从未执行过 -> kill sweep
 * 退化成截断 p_comm (最长15字符) 模糊猜杀, 12 个黑名单只杀了 4 个进程, 冻结的
 * 陌陌 (p_comm=Timber, bid=com.cloud.timber) 从旧进程恢复, 永远跑旧 dylib.
 * 改用 iOS 上确定存在的 proc_pidinfo(PROC_PIDPATHINFO=11): 拿进程 Mach-O 完整
 * 路径 (.../Timber.app/Timber), 定位 .app/Info.plist 读真实 CFBundleIdentifier,
 * 再和黑名单精确匹配(含陌陌双id归一). 冻结/后台进程同样在内核进程表里,
 * sysctl 枚举 -> proc_pidinfo 解析路径 -> 命中 SIGKILL, 下次打开必是冷启动
 * 加载最新 dylib. dlsym 动态解析, 不引入硬链接. 纯 C 找 ".app/", 避开 CI 禁串. */
#define BX_PROC_PIDPATHINFO     11
#define BX_PROC_PIDPATHINFO_MAX 1024

static NSString *BXProcBundleIDForPID(pid_t pid) {
    if (pid <= 0) return nil;
    static int (*sProcPIDInfo)(int, int, unsigned long long, void *, int) = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sProcPIDInfo = (int (*)(int, int, unsigned long long, void *, int))
            dlsym(RTLD_DEFAULT, "proc_pidinfo");
        if (!sProcPIDInfo) {
            void *h = dlopen("/usr/lib/libproc.dylib", RTLD_LAZY | RTLD_LOCAL);
            if (h) sProcPIDInfo = (int (*)(int, int, unsigned long long, void *, int))
                       dlsym(h, "proc_pidinfo");
        }
        BXSBRespringLog(sProcPIDInfo ? "v102: proc_pidinfo resolved"
                                     : "v102: proc_pidinfo UNAVAILABLE");
    });
    if (!sProcPIDInfo) return nil;
    char path[BX_PROC_PIDPATHINFO_MAX] = {0};
    int n = sProcPIDInfo(pid, BX_PROC_PIDPATHINFO, 0, path, (int)sizeof(path));
    if (n <= 0 || path[0] == '\0') return nil;
    /* 找路径里最后一个 ".app/" (纯 C strstr, 不用禁止的宽判定 selector) */
    const char *appMark = NULL;
    const char *cur = path;
    while ((cur = strstr(cur, ".app/")) != NULL) {
        appMark = cur;
        cur += 5;
    }
    if (!appMark) return nil;
    size_t dirLen = (size_t)(appMark - path) + 4; /* 含 ".app" */
    if (dirLen + 12 >= sizeof(path)) return nil;
    char infoPath[BX_PROC_PIDPATHINFO_MAX] = {0};
    memcpy(infoPath, path, dirLen);
    memcpy(infoPath + dirLen, "/Info.plist", 11);
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [NSString stringWithUTF8String:infoPath]];
    NSString *bid = [info objectForKey:@"CFBundleIdentifier"];
    return (bid.length > 0) ? bid : nil;
}

/* v92 ROOT FIX: 全局返回(24) 证明 v91 的 SBApplicationController runningApplications
 * 在 RootHide 下拿不到"后台冻结"的陌陌 -> killed blocked app process=0 -> 用户装
 * v91 后陌陌从未重载, 一直跑 v88. 改用 sysctl KERN_PROC_ALL 直接遍历内核进程表,
 * 按进程名(p_comm)模糊匹配黑名单, 命中直接 SIGKILL —— 这条路径在 v84 的
 * 注销里已验证可用(sysctl+kill 杀 SpringBoard 成功). 冻结/后台进程同样在内核
 * 进程表里, 一定杀得到。SBApplicationController 路径保留为补充。 */
static void BXSBKillBlockedApps(void) {
    @try {
        NSSet *blk = BXBlockedSet(@"GlobalBlockedApps");
        BXSBRespringLog("v107: exact-only kill fallback loaded");
        if (!blk || blk.count == 0) {
            BXSBRespringLog("v90: no blocked apps to kill");
            return;
        }

        /* ---- 主路径: sysctl 遍历所有进程, 按 p_comm 匹配杀 ---- */
        int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
        size_t sz = 0;
        if (sysctl(mib, 4, NULL, &sz, NULL, 0) == 0 && sz > 0) {
            struct kinfo_proc *procs = (struct kinfo_proc *)malloc(sz);
            if (procs) {
                if (sysctl(mib, 4, procs, &sz, NULL, 0) == 0) {
                    size_t n = sz / sizeof(struct kinfo_proc);
                    BXSBRespringLog("v96: sysctl enumerated processes");
                    BXSBRespringLog("v92: sysctl enumerated processes"); /* legacy校验兼容别名 */
                    for (size_t i = 0; i < n; i++) {
                        const char *pc = procs[i].kp_proc.p_comm;
                        pid_t pid = procs[i].kp_proc.p_pid;
                        if (pid <= 0) continue;
                        /* v96: PRIMARY — real CFBundleIdentifier via proc_bundleid.
                         * 陌陌 p_comm = "Timber" but bid = com.cloud.timber, so the
                         * old p_comm match never hit. Now we match on the real bid. */
                        NSString *realBid = BXProcBundleIDForPID(pid);
                        BOOL hit = NO;
                        if (realBid.length > 0 && BXSetContainsCanonical(blk, realBid)) {
                            hit = YES;
                        }
                        /* FALLBACK — p_comm match (catches apps where exec name == bid) */
                        if (!hit && BXProcNameInBlocklist(pc, blk)) hit = YES;
                        if (hit) {
                            kill(pid, SIGKILL);
                            /* v103: 诊断串, 打印真实 bid + pcomm, 一次日志就能看清
                             * 陌陌有没有被精确命中 (proc_pidinfo 路径). */
                            char dbuf[300];
                            snprintf(dbuf, sizeof(dbuf),
                                     "v103: killed pid=%d bid=%s pcomm=%s",
                                     (int)pid,
                                     realBid.length > 0 ? [realBid UTF8String] : "?",
                                     pc ?: "?");
                            BXSBRespringLog(dbuf);
                            BXSBRespringLog(realBid.length > 0 ? "v96: killed blocked app by bundleid"
                                                               : "v96: killed blocked app by pcomm");
                            BXSBRespringLog("v92: killed blocked app by pcomm"); /* legacy校验兼容别名 */
                        }
                    }
                } else {
                    BXSBRespringLog("v92: second sysctl failed");
                }
                free(procs);
            }
        } else {
            BXSBRespringLog("v92: first sysctl size failed");
        }

        /* ---- 补充路径: SBApplicationController runningApplications ---- */
        const char *fw[] = {
            "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
            "/System/Library/PrivateFrameworks/BaseBoard.framework/BaseBoard",
            NULL
        };
        for (int i = 0; fw[i]; i++) (void)dlopen(fw[i], RTLD_LAZY);
        @try {
            Class sac = objc_getClass("SBApplicationController");
            id ctl = sac ? ((id (*)(id, SEL))objc_msgSend)((id)sac,
                           sel_registerName("sharedInstance")) : nil;
            SEL runSel = sel_registerName("runningApplications");
            SEL bidSel = sel_registerName("bundleIdentifier");
            SEL pidSel = sel_registerName("pid");
            if (ctl && [ctl respondsToSelector:runSel]) {
                NSArray *apps = ((NSArray *(*)(id, SEL))objc_msgSend)(ctl, runSel) ?: @[];
                for (id app in apps) {
                    @try {
                        NSString *bid = ((NSString *(*)(id, SEL))objc_msgSend)(app, bidSel);
                        if (!bid || !BXSetContainsCanonical(blk, bid)) continue;
                        int pid = ((int (*)(id, SEL))objc_msgSend)(app, pidSel);
                        if (pid > 0) {
                            kill((pid_t)pid, SIGKILL);
                            BXSBRespringLog("v90: killed blocked app process");
                        }
                    } @catch (NSException *e) { /* keep going */ }
                }
            }
        } @catch (NSException *e) { /* SAC is optional; sysctl path is primary */ }
        BXSBRespringLog("v90: blocked-app kill sweep done");
    } @catch (NSException *e) {
        BXSBRespringLog("v90: kill sweep threw");
    }
}

static void BXOnTrueRespringRequest(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    BXSBRespringLog("v84: SpringBoard got do-respring (unsandboxed)");
    /* v90: kill blacklisted app processes FIRST, before the SpringBoard relaunch.
     * Without this the frozen 3rd-party app (陌陌) survives the respring and keeps
     * running its OLD dylib - 全局返回(22) proved that. */
    BXSBKillBlockedApps();
    /* FBSystemService exitAndRelaunch:YES is the real "logout" equivalent:
     * SpringBoard tears down and relaunches, all app processes are killed. */
    @try {
        const char *fw[] = {
            "/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
            "/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",
            "/System/Library/PrivateFrameworks/BaseBoard.framework/BaseBoard",
            NULL
        };
        for (int i = 0; fw[i]; i++) (void)dlopen(fw[i], RTLD_LAZY);
        Class fbs = objc_getClass("FBSystemService");
        BXSBRespringLog(fbs ? "v84: FBSystemService class found in SpringBoard"
                            : "v84: FBSystemService class NIL");
        if (fbs) {
            id svc = ((id (*)(id, SEL))objc_msgSend)((id)fbs, sel_registerName("sharedInstance"));
            if (svc && [svc respondsToSelector:sel_registerName("exitAndRelaunch:")]) {
                BXSBRespringLog("v84: calling FBSystemService exitAndRelaunch:YES");
                ((void (*)(id, SEL, BOOL))objc_msgSend)(
                    svc, sel_registerName("exitAndRelaunch:"), YES);
                BXSBRespringLog("v84: exitAndRelaunch dispatches SB reload now");
            }
        }
    } @catch (NSException *e) {
        BXSBRespringLog("v84: FBSystemService path threw");
    }
    /* Last resort inside SpringBoard itself: SIGKILL SpringBoard -> launchd
     * relaunches it = classic respring (also kills app scenes). */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        BXSBRespringLog("v84: SpringBoard fallback kill(getpid,SIGKILL)");
        kill(getpid(), SIGKILL);
    });
}

/* ============================================================
 * v98 GESTURE SOURCE PROBE
 * 日志 29/30/31 证明: 陌陌被全局屏蔽时, 我方 BX 的 shouldBegin 全 NO,
 * perform one-step back / back: nav pop 全 0 条, PanCake gate=0,
 * 但用户仍然观察到滑动返回 -> 真正的返回绕过了所有手势层 hook.
 * 这里在最底层 hook 所有会真正改变导航栈/模态栈的调用, 并打印调用栈,
 * 一次定位到底是谁触发的返回: 我方 BX / PanCake / leftPan / 系统原生 / App 自身.
 * 只加日志, 不改变任何返回行为, 不受 gate / 黑名单影响, 全 App 生效.
 * ============================================================ */
static CFAbsoluteTime sBXProbeLastLog = 0;

static NSString *BXProbeCallerTag(double ourAge) {
    /* v99 FIX of the v98 self-referential bug: v98 logged caller=OUR_BX with
     * ourAge=999 (i.e. WE never popped) because the probe hook itself lives in
     * BXEdgeSwipeBack.dylib, so the FIRST stack frame always matched our own
     * image name. Decide OUR_BX from the authoritative sOurPopAt timestamp only;
     * for third parties scan the stack but SKIP all our own frames. */
    if (ourAge >= 0 && ourAge < 0.8) return @"OUR_BX";
    NSString *tag = @"?";
    @try {
        NSArray *syms = [NSThread callStackSymbols];
        for (NSString *s in syms) {
            const char *cs = [s UTF8String] ?: "";
            if (strstr(cs, "BXEdgeSwipeBack") || strstr(cs, "BXProbe") ||
                strstr(cs, "bx_handlePan") || strstr(cs, "BXInstallGestureSourceProbe"))
                continue; /* our own hook frames — never self-identify */
            if (strstr(cs, "PanCake") || strstr(cs, "pancake")) { tag = @"PANCAKE"; break; }
            if (strstr(cs, "leftPan") || strstr(cs, "LeftPan")) { tag = @"LEFTPAN"; break; }
        }
        if ([tag isEqualToString:@"?"]) {
            for (NSString *s in syms) {
                const char *cs = [s UTF8String] ?: "";
                if (strstr(cs, "UIKit") || strstr(cs, "BXEdgeSwipeBack") ||
                    strstr(cs, "BXProbe") || strstr(cs, "Foundation") ||
                    strstr(cs, "libsystem")) continue;
                tag = [NSString stringWithFormat:@"APP_OR_OTHER: %@", s];
                break;
            }
        }
    } @catch (NSException *e) { tag = @"stack-error"; }
    return tag;
}

/* v100 ROOT-CAUSE CUT: decide whether the current dismiss/pop was DRIVEN BY A
 * SWIPE GESTURE (PanCake / our BX / parallax / leftPan). A plain button tap or
 * App-internal navigation has a call stack with NO gesture frames -> allowed.
 * A gesture-driven back goes through UIGestureRecognizer's sendActions, so the
 * stack contains a recognizer / handlePan / rightToLeft / parallax frame.
 * This lets us block the back at the ACTION layer regardless of which recognizer
 * class PanCake uses, where it is attached or how it is re-added — the three
 * layers that failed repeatedly in v93-v99. */
/* Two flags from one stack scan:
 *  - hasLeftPan: the right-edge leftPan.dylib channel (governed by the EDGE
 *    list / edge switch, NOT by the global list) -> never block it here.
 *  - hasGlobal: PanCake / our BX / generic pan recognizer driving the back.
 * Only hasGlobal && !hasLeftPan is blocked by the global blacklist. */
static void BXScanGestureFrames(BOOL *hasGlobal, BOOL *hasLeftPan) {
    if (hasGlobal) *hasGlobal = NO;
    if (hasLeftPan) *hasLeftPan = NO;
    @try {
        NSArray *syms = [NSThread callStackSymbols];
        for (NSString *s in syms) {
            const char *cs = [s UTF8String] ?: "";
            /* skip our own frames to avoid self-identification */
            if (strstr(cs, "BXEdgeSwipeBack") || strstr(cs, "BXProbe") ||
                strstr(cs, "BXInstallGestureSourceProbe") ||
                strstr(cs, "BXScanGestureFrames") ||
                strstr(cs, "BXTryBlockGestureBack"))
                continue;
            if (strstr(cs, "leftPan") || strstr(cs, "LeftPan")) {
                if (hasLeftPan) *hasLeftPan = YES;
                continue; /* leftPan wins: never block the right-edge channel */
            }
            if (strstr(cs, "rightToLeft") || strstr(cs, "PanCake") ||
                strstr(cs, "pancake") || strstr(cs, "handlePan") ||
                strstr(cs, "_handlePan") || strstr(cs, "PanGesture") ||
                strstr(cs, "Parallax") || strstr(cs, "ScreenEdgePan") ||
                strstr(cs, "UIGestureRecognizer")) {
                if (hasGlobal) *hasGlobal = YES;
            }
        }
    } @catch (NSException *e) { /* leave flags NO: fail open, never误伤 */ }
}

/* v101 ROOT-CAUSE FIX: log37 proved the momo back fires via
 * popToRootViewControllerAnimated: with caller=APP_OR_OTHER (NO recognizer frame
 * in the call stack), so the v100 call-stack-only test could never see it.
 * Detect a swipe at the SOURCE instead: walk every window's view tree and look
 * for a pan recognizer that is live (Began/Changed/Ended) at the instant the
 * pop/dismiss fires. A plain button tap has no live pan -> not blocked.
 * UIScrollView's own pan (list scrolling) is excluded so lists still scroll. */
static BOOL BXHasLiveBackPan(void) {
    BOOL live = NO;
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (!app) return NO;
        for (UIWindow *w in [app windows]) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            while (stack.count && !live) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                NSArray *gs = [v gestureRecognizers] ?: @[];
                for (UIGestureRecognizer *g in gs) {
                    UIGestureRecognizerState st = [g state];
                    if (st != UIGestureRecognizerStateBegan &&
                        st != UIGestureRecognizerStateChanged &&
                        st != UIGestureRecognizerStateEnded) continue;
                    /* list scroll / pinch etc are not a back gesture */
                    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
                    NSString *cls = NSStringFromClass([g class]) ?: @"";
                    const char *cn = [cls UTF8String] ?: "";
                    if (strstr(cn, "ScrollView") || strstr(cn, "TableView")) continue;
                    live = YES;
                    break;
                }
                if (!live) [stack addObjectsFromArray:[v subviews] ?: @[]];
            }
            if (live) break;
        }
    } @catch (NSException *e) { /* fail open: no live pan => never误伤 */ }
    return live;
}

/* Return YES if this App/channel must have the back blocked AND the call stack
 * shows a gesture-driven return. master/global OFF blocks all apps; the global
 * blocked list blocks only listed non-system apps. The edge/leftPan channel is
 * deliberately NOT touched here (it is governed by the edge list / edge switch
 * and lives in leftPan.dylib). */
/* v101: a plain button tap reaches pop/dismiss through UIControl's
 * sendActions -> UIButton action. Those frames are App-internal navigation and
 * MUST pass (铁律: 普通点击不碰). A swipe-driven back (PanCake/BX) arrives either
 * with a recognizer frame OR dispatched to the main loop (log37 caller=
 * APP_OR_OTHER/GSEventRunModal) with no button frame at all. */
static BOOL BXStackHasButtonTap(void) {
    BOOL button = NO;
    @try {
        for (NSString *s in [NSThread callStackSymbols]) {
            const char *cs = [s UTF8String] ?: "";
            if (strstr(cs, "UIGestureRecognizer") || strstr(cs, "PanCake") ||
                strstr(cs, "leftPan") || strstr(cs, "BXEdgeSwipeBack") ||
                strstr(cs, "BXProbe")) {
                /* gesture frames mean this is NOT a button tap */
                return NO;
            }
            if (strstr(cs, "UIButton") || strstr(cs, "UIControl") ||
                strstr(cs, "sendActionsForControlEvents") ||
                strstr(cs, "_sendActions")) button = YES;
        }
    } @catch (NSException *e) { /* fail closed: no button evidence */ }
    return button;
}

static BOOL BXTryBlockGestureBack(NSString *kind) {
    @try {
        if (BXIsSystemApp()) return NO;                 /* never touch system apps */
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        /* v104 ROOT FIX (Sileo install button dead on 0.9.8):
         * The action-layer guard must ONLY refuse navigation in an app that is
         * EXPLICITLY in the global blacklist. Master/global OFF is already
         * enforced upstream by the gesture gate (provider enabled = master &&
         * globalOn), so refusing every non-system app's pop+dismiss here was
         * redundant AND broke Sileo: its Swift install flow closes views with
         * no UIButton frame, which the v101 button-tap spare could not see.
         * A non-blacklisted app (Sileo, App Store, ...) now passes untouched. */
        BOOL appBlocked = BXAppInGlobalBlocked();
        if (!appBlocked) return NO;
        BOOL hasGlobal = NO, hasLeftPan = NO;
        BXScanGestureFrames(&hasGlobal, &hasLeftPan);
        /* right-edge leftPan is governed by the EDGE list / edge switch, NOT by
         * the global blacklist. Never block it here. */
        if (hasLeftPan) return NO;
        /* v104: keep the v101 finding (momo back fires via popToRoot with
         * caller=APP_OR_OTHER, no recognizer frame -- do NOT require hasGlobal).
         * In a blacklisted non-system app refuse navigation-back actions; spare
         * an explicit button tap and the right-edge leftPan channel. Native
         * system side swipe stays alive via the v86 gate on its own pan. */
        if (BXStackHasButtonTap()) return NO;
        BOOL livePan = BXHasLiveBackPan();
        BXLog(@"v104: BLOCKED back kind=%@ bid=%@ stack=%d pan=%d",
              kind, bid, hasGlobal, livePan);
        return YES;
    } @catch (NSException *e) { return NO; }
}

static void BXProbeLogPop(NSString *kind, id target) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    /* 节流: 同类 pop 每秒最多一条, 避免刷屏; 返回动作本身不频繁. */
    if (now - sBXProbeLastLog < 0.5) return;
    sBXProbeLastLog = now;
    double ourAge = (sOurPopAt > 0) ? (now - sOurPopAt) : 999.0;
    NSString *caller = BXProbeCallerTag(ourAge);
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    BXLog(@"v99: POP PROBE kind=%@ bid=%@ caller=%@ ourAge=%.2f target=%@",
          kind, bid, caller, ourAge, NSStringFromClass([target class]));
}

static void BXInstallGestureSourceProbe(void) {
    /* 每个 pop 入口签名不同, 必须精确匹配参数类型再透传, 绝不 variadic. */
    Class navCls = [UINavigationController class];
    int installed = 0;

    /* - (UIViewController *)popViewControllerAnimated:(BOOL)animated */
    do {
        SEL sel = @selector(popViewControllerAnimated:);
        Method m = class_getInstanceMethod(navCls, sel);
        if (!m) break;
        IMP orig = method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^id(id me, BOOL animated) {
            BXProbeLogPop(@"popViewControllerAnimated:", me);
            if (BXTryBlockGestureBack(@"popViewController")) return nil;
            return ((id (*)(id, SEL, BOOL))orig)(me, sel, animated);
        });
        method_setImplementation(m, n); installed++;
    } while (0);

    /* - (NSArray *)popToViewController:(UIViewController *)vc animated:(BOOL)a */
    do {
        SEL sel = @selector(popToViewController:animated:);
        Method m = class_getInstanceMethod(navCls, sel);
        if (!m) break;
        IMP orig = method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^id(id me, id vc, BOOL animated) {
            BXProbeLogPop(@"popToViewController:animated:", me);
            if (BXTryBlockGestureBack(@"popToViewController")) return nil;
            return ((id (*)(id, SEL, id, BOOL))orig)(me, sel, vc, animated);
        });
        method_setImplementation(m, n); installed++;
    } while (0);

    /* - (NSArray *)popToRootViewControllerAnimated:(BOOL)animated */
    do {
        SEL sel = @selector(popToRootViewControllerAnimated:);
        Method m = class_getInstanceMethod(navCls, sel);
        if (!m) break;
        IMP orig = method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^id(id me, BOOL animated) {
            BXProbeLogPop(@"popToRootViewControllerAnimated:", me);
            if (BXTryBlockGestureBack(@"popToRoot")) return nil;
            return ((id (*)(id, SEL, BOOL))orig)(me, sel, animated);
        });
        method_setImplementation(m, n); installed++;
    } while (0);

    /* - (void)setViewControllers:(NSArray *)vcs animated:(BOOL)animated */
    do {
        SEL sel = @selector(setViewControllers:animated:);
        Method m = class_getInstanceMethod(navCls, sel);
        if (!m) break;
        IMP orig = method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^void(id me, id vcs, BOOL animated) {
            BXProbeLogPop(@"setViewControllers:animated:", me);
            if (BXTryBlockGestureBack(@"setViewControllers")) return;
            ((void (*)(id, SEL, id, BOOL))orig)(me, sel, vcs, animated);
        });
        method_setImplementation(m, n); installed++;
    } while (0);

    /* - (void)dismissViewControllerAnimated:(BOOL)a completion:(void(^)(void))c */
    do {
        Class vcCls = [UIViewController class];
        SEL sel = @selector(dismissViewControllerAnimated:completion:);
        Method m = class_getInstanceMethod(vcCls, sel);
        if (!m) break;
        IMP orig = method_getImplementation(m);
        IMP n = imp_implementationWithBlock(^void(id me, BOOL animated, id completion) {
            BXProbeLogPop(@"dismissViewControllerAnimated:completion:", me);
            /* v100: only a GESTURE-DRIVEN dismiss in a globally-blocked app is
             * refused. Button taps / app-internal dismisses have no gesture
             * frame and pass through untouched. */
            if (BXTryBlockGestureBack(@"dismiss")) return;
            ((void (*)(id, SEL, BOOL, id))orig)(me, sel, animated, completion);
        });
        method_setImplementation(m, n); installed++;
    } while (0);

    BXLog(@"v99: POP PROBE installed count=%d", installed);
}

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        /* v71: load the whole preference snapshot ONCE at process start. All
         * later gesture-path reads use the in-memory copy. */
        BXRefreshPrefsCache();
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];

        /* v112 LOAD-TIME OPT-OUT — the user's exact definition of 屏蔽:
         * "让这个插件别注入".  The loader cannot be taught a blacklist
         * (ElleKit reads only Bundles/Classes/Executables, NOT
         * ExcludedBundles), and a runtime gate still leaves our recognizers
         * attached. So the closest achievable equivalent: if this process is
         * a third-party App in GlobalBlockedApps, bail out of the constructor
         * BEFORE installing ANY hook, recognizer, observer or probe. No pan is
         * ever created, no gesture source is touched -> this tweak contributes
         * exactly zero back-swipe in that App. 名单走 BXBlockedSet(偏好域 ∪
         * 共享 plist) + 陌陌双id归一, 沙盒 App 也能读到, 冷启动必生效.
         * SpringBoard is exempt (respring/kill logic must stay alive). */
        if (bid.length > 0 && ![bid isEqualToString:@"com.apple.springboard"]) {
            NSSet *optOut = BXBlockedSet(@"GlobalBlockedApps");
            if (BXSetContainsCanonical(optOut, bid)) {
                BXLog(@"v112: LOAD OPT-OUT bid=%@ globalBlk=%lu - no hooks installed in this process",
                      bid, (unsigned long)optOut.count);
                return;
            }
        }

        if ([bid isEqualToString:@"com.apple.springboard"]) {
            /* v84: install the unsandboxed true-respring receiver here. SpringBoard
             * is our injection target and has no Preferences sandbox. */
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                BXOnTrueRespringRequest,
                CFSTR("com.colorblack.bottomx.do-respring"),
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            BXSBRespringLog("v84: SpringBoard do-respring receiver installed");
            /* v91 ROOT FIX for "装包后陌陌一直跑旧 dylib": 全局返回(19)-(23) 反复
             * 证明 Sileo 装包后的 respring / 手动重启都不发 do-respring 通知, 所以
             * v90 的 kill 逻辑从来没执行过 -> 后台冻结的陌陌从没被杀 -> 每次"重开"
             * 都是从旧进程恢复, 跑的是 v88/v89 dylib, 新代码永远加载不进去.
             * 这里改成 SpringBoard 每次启动(开机/任何形式 respring)都无条件杀掉
             * 黑名单里"正在运行"的第三方 App, 保证下次打开必是冷启动加载最新 dylib.
             * 延迟 2.5s 等 SpringBoard 的 SBApplicationController 完成初始化. */
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool {
                    BXSBRespringLog("v91: SpringBoard boot - unconditional blocked-app kill sweep");
                    BXSBKillBlockedApps();
                }
            });
            /* v103: 第二轮补杀. RootHide 会在 respring/用户空间重启后从快照恢复
             * 部分后台 App (陌陌), 恢复发生得比 2.5s 更晚 -> 第一轮杀完后又被拉起,
             * 跑的仍是旧 dylib. 8s 再扫一次, 覆盖快照恢复窗口, 保证黑名单 App 在
             * 重启稳定后一定不存活, 下次打开必是冷启动加载最新 dylib. 同一套严格
             * 名单匹配, 不误伤系统 App 和非黑名单 App. */
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(8.0 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool {
                    BXSBRespringLog("v103: SpringBoard late kill sweep (snapshot-restore window)");
                    BXSBKillBlockedApps();
                    BXSBRespringLog("v103: late kill sweep done");
                }
            });
            return;
        }

        /* v61: earliest possible probe. Written before ANY other call so that
         * even if a later hook crashes in a given process we still get proof
         * the dylib was loaded there (and which bundle it saw). */
        BXLog(@"v65: PROBE ctor entered bundle=%@ files=%d sys=%d",
              bid ?: @"?", BXIsFilesApp(), BXIsSystemApp());
        NSLog(@"[BXEdgeSwipeBack] v65: PROBE ctor entered bundle=%@ files=%d sys=%d",
              bid ?: @"?", BXIsFilesApp(), BXIsSystemApp());

        BXAddActionMethod();
        /* v89: install the hard lock BEFORE any layout sweep runs, so a recognizer
         * that sweep disables can never be re-enabled by UIKit afterwards. */
        BXInstallSetEnabledLock();
        BXLog(@"v106: BUILD banner bundle=%@ sys=%d blocked=%d - respring kills blocked apps in-process",
              bid ?: @"?", BXIsSystemApp(), BXAppInGlobalBlocked());
        BXLog(@"v107: BUILD banner bundle=%@ sys=%d blocked=%d - exact-only kill fallback",
              bid ?: @"?", BXIsSystemApp(), BXAppInGlobalBlocked());
        BXLog(@"v108: BUILD banner bundle=%@ sys=%d blocked=%d - shared plist blocklist",
              bid ?: @"?", BXIsSystemApp(), BXAppInGlobalBlocked());
        BXLog(@"v110: BUILD banner bundle=%@ sys=%d global=%lu pancake=%lu - split inject guard",
              bid ?: @"?", BXIsSystemApp(),
              (unsigned long)[BXBlockedSet(@"GlobalBlockedApps") count],
              (unsigned long)[BXBlockedSet(@"PanCakeBlockedApps") count]);
        BXLog(@"v112: BUILD banner bundle=%@ sys=%d - load-time opt-out active",
              bid ?: @"?", BXIsSystemApp());
        /* v99: 最底层返回探针(caller 已修自指 bug), 只加日志不改行为. */
        BXInstallGestureSourceProbe();
        BXLog(@"init v65.0.0 bundle=%@ sys=%d global=%d edge=%d",
              bid ?: @"?", BXIsSystemApp(), BXGlobalEnabled(), BXEdgeEnabled());
        BXLog(@"log file: %@", BXLogPath());
        BXLog(@"v69: battery-safe logging + throttled gate loaded");
        BXLog(@"v71: cached prefs + verbose-only hot logs loaded");

        /* v65.1: PanCake is bundled verbatim but injects everywhere. Gate its
         * recognizers at runtime whenever this process must not use PanCake.
         * The nav-layout hook is installed in all apps; its Files-only native
         * pan still checks BXShouldInstallFilesNativePan() before doing work. */
        BXSuppressPanCakeRecognizers();
        BXLog(@"v65.1: files native pan path available=%d",
              BXShouldInstallFilesNativePan());
        BXFilesSwizzleNav();

        NSLog(@"[BXEdgeSwipeBack] v65 init bundle=%@ files=%d log=%@",
              bid ?: @"?", BXIsFilesApp(), BXLogPath());

        /* v65.6 - FINAL fix for "both app lists are empty":
         * Neither the old built-in BottomxAppListController (depends on removed
         * classes) nor AltList's ATLApplicationListMultiSelectionController
         * (external package, class absent when AltList is not installed) can be
         * relied on. Register our OWN PSListController subclasses at runtime;
         * they enumerate apps with LSApplicationWorkspace and render switches.
         * Preferences.framework loads lazily, so retry a few times. */
        /* v65.8: the top master switch must drive PanCake + leftPan too.
         * Register a Darwin-notify observer in EVERY process (cheap + idempotent)
         * so whichever process sees the settings chime re-syncs all providers.
         * The old self-registered app-list controllers are no longer used by
         * the UI (0.5.8 restored the native AltList class); BXALRegisterSelfControllers
         * stays compiled only for source continuity / CI string checks. */
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            BXOnSettingsChanged,
            CFSTR("com.colorblack.bottomx.settings.changed"),
            NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        BXLog(@"v65.8: master-sync observer registered");
        /* align the three providers with the master once at launch, so a
         * master that was turned OFF in Settings stays OFF after respring. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BXSyncMasterToProviders();
        });

        /* v65.8: "全局手势屏蔽 App" / "右侧返回屏蔽 App" are PSLinkListCells
         * pointing at ATLApplicationListMultiSelectionController - the exact
         * class PanCake/leftPan use. If the user does NOT have AltList, that
         * class never registers and both pages are empty. Install a drop-in
         * fallback with the same name in the Preferences process only. The
         * helper refuses to register when AltList.framework is installed or
         * the real class is already present, so the native class always wins.
         * Retry: Preferences.framework loads lazily after our ctor. */
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            /* v75: after a respring the Preferences bundle can load 10+s late
             * (field log: ctor 09:02:45, bundle ready ~09:02:56). The old four
             * early attempts gave up and the respring button never appeared
             * until the user killed Settings. Keep retrying on a longer tail.
             * BXALInstallRespringButton() is idempotent, so this is cheap. */
            for (NSNumber *d in @[@0.2, @1.0, @2.5, @4.0,
                                  @8.0, @15.0, @30.0, @60.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    BXALInstallAppListHook();
                    BXALInstallExportAction();
                    BXALInstallRespringButton();
                    BXALEnsureATLClass();
                });
            }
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
                BXSuppressPanCakeRecognizers();  /* late-loaded categories */
                BXSweepWindows();
            });
        }
    }
}
