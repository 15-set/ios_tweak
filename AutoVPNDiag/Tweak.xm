#import <Foundation/Foundation.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>

/*
 * AutoVPNDiag v1.3 — 写入链定位 + 幂等补写。
 * v1.1 教训：hook setPreferenceValue:specifier: 里用 performSelector:@selector(identifier)
 *   （PSSpecifier 无此方法）抛异常被 @catch 吞，arm64 异常展开破坏 %orig 参数。
 * v1.3 规避：取 key 用 respondsToSelector + name（PSSpecifier 标准方法），绝不 @try/@catch，
 *   绝不改 %orig 参数；%orig 原样先调用，再幂等补写到目标域。
 *
 * v1.3 记录：
 *   - SETHIT  : 拨开关时 setPreferenceValue:specifier: 的 key/value/类
 *   - READHIT : 读开关时 readPreferenceValue: 的 key/value
 *   - SETFIX  : 补写到 com.snail.autovpnpref 域后的同步结果与回读
 *   - CFPREF/PLIST/IMAGE/AFTER_TOGGLE/ALTLIST : 沿用 v1.2 只读快照
 */
static NSString *const kDiagLog   = @"/var/mobile/Library/Preferences/com.king.autovpndiag.log";
static NSString *const kNotifyName = @"com.snail.autovpnpref/ReloadPrefs";
static NSString *const kDomain    = @"com.snail.autovpnpref";
static NSString *const kPrefPath  = @"/var/mobile/Library/Preferences/com.snail.autovpnpref.plist";

@class PSListController;

static NSDateFormatter *sFmt = nil;
static NSMutableDictionary *sLast = nil;

static void avdiag_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sFmt = [[NSDateFormatter alloc] init];
        sFmt.dateFormat = @"MM-dd HH:mm:ss";
        sLast = [NSMutableDictionary new];
    });
}

static void AVLog(NSString *tag, NSString *msg) {
    avdiag_init();
    NSString *dk = [tag stringByAppendingFormat:@"|%@", msg];
    NSDate *last = sLast[dk];
    NSTimeInterval nowT = [[NSDate date] timeIntervalSince1970];
    if (last && (nowT - [last timeIntervalSince1970]) < 2.0) return;
    sLast[dk] = [NSDate date];
    if (sLast.count > 256) [sLast removeAllObjects];
    NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                      [sFmt stringFromDate:[NSDate date]], tag, msg];
    FILE *f = fopen([kDiagLog fileSystemRepresentation], "a");
    if (f) { fputs([line UTF8String], f); fclose(f); }
}

static NSString *Brief(id obj) {
    if (!obj) return @"(nil)";
    NSString *s = [obj description];
    return s.length > 160 ? [[s substringToIndex:160] stringByAppendingString:@"..."] : s;
}

static BOOL IsTargetKey(id key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    if ([key hasPrefix:@"needVPNApp"] || [key hasPrefix:@"noNeedVPNApp"]) return YES;
    static NSArray *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"isEnabled", @"isEnabledIndicator", @"indicatorColor",
                 @"isHideOriginalVPN", @"isTrunonVPNAfterSpring",
                 @"isTrunoffVPNOnSpringBoard", @"isTurnHoldWhenPlaying",
                 @"isTurnoffVPNWhenLocked", @"isTurnoffVPNWhenDeleted"];
    });
    return [keys containsObject:key];
}

/* 安全取 PSSpecifier 的 key：用 name（PSSpecifier 标准方法），先 respondsToSelector 检查，
 * 绝不用 v1.1 的 identifier（不存在→异常展开）。参数用 id，编译器动态派发。 */
static NSString *AVSpecKey(id spec) {
    if (!spec || ![spec respondsToSelector:@selector(name)]) return nil;
    NSString *k = [spec name];
    return [k isKindOfClass:[NSString class]] ? k : nil;
}

static BOOL AVIsPrefsProcess(void) {
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    return [bundle isEqualToString:@"com.apple.Preferences"];
}

/* 预加载 AltList.framework（设置页宿主，沿用 v1.1/v1.2，纯 dlopen 不改二进制） */
static void AVPreloadAltList(void) {
    NSMutableArray *cands = [NSMutableArray array];
    [cands addObject:@"/var/jb/Library/Frameworks/AltList.framework/AltList"];
    [cands addObject:@"/var/jb/usr/lib/AltList.framework/AltList"];
    NSArray *bases = @[@"/var/containers/Bundle/Application",
                       @"/var/containers/Data/SystemGroup",
                       @"/var/containers/Data/Application"];
    for (NSString *base in bases) {
        DIR *d = opendir([base fileSystemRepresentation]);
        if (!d) continue;
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            NSString *nm = [NSString stringWithUTF8String:e->d_name];
            if ([nm rangeOfString:@"jbroot"].location == NSNotFound) continue;
            NSString *root = [base stringByAppendingPathComponent:nm];
            [cands addObject:[root stringByAppendingPathComponent:@"Library/Frameworks/AltList.framework/AltList"]];
            [cands addObject:[root stringByAppendingPathComponent:@"usr/lib/AltList.framework/AltList"]];
        }
        closedir(d);
    }
    BOOL ok = NO;
    for (NSString *p in cands) {
        struct stat st;
        BOOL exists = (stat([p fileSystemRepresentation], &st) == 0);
        if (!exists) continue;
        AVLog(@"ALTLIST", [NSString stringWithFormat:@"cand %@ exists=1", p]);
        void *h = dlopen([p fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            AVLog(@"ALTLIST", [NSString stringWithFormat:@"DLOADED %@", p]);
            ok = YES;
            break;
        } else {
            const char *err = dlerror();
            AVLog(@"ALTLIST", [NSString stringWithFormat:@"FAIL %@ err=%s", p, err ? err : "?"]);
        }
    }
    AVLog(@"ALTLIST", [NSString stringWithFormat:@"preload result=%d", ok]);
}

/* 只读快照：CFPreferences 值 + plist 磁盘内容 + 本体是否加载 */
static void AVDumpPrefs(NSString *when) {
    static NSArray *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"isEnabled", @"isEnabledIndicator", @"indicatorColor",
                 @"isHideOriginalVPN", @"isTrunonVPNAfterSpring",
                 @"isTrunoffVPNOnSpringBoard", @"isTurnHoldWhenPlaying",
                 @"isTurnoffVPNWhenLocked", @"isTurnoffVPNWhenDeleted"];
    });
    for (NSString *k in keys) {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue(
            (__bridge CFStringRef)k, (__bridge CFStringRef)kDomain));
        if (IsTargetKey(k))
            AVLog(@"CFPREF", [NSString stringWithFormat:@"%@ %@=%@", when, k, Brief(v)]);
    }
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:kPrefPath];
    AVLog(@"PLIST", [NSString stringWithFormat:@"%@ %@", when, Brief(disk)]);
    BOOL bodyLoaded = NO;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm && strstr(nm, "AutoVPN.dylib")) { bodyLoaded = YES; break; }
    }
    AVLog(@"IMAGE", [NSString stringWithFormat:@"%@ AutoVPN.dylib loaded=%d imgs=%u",
                     when, bodyLoaded, n]);
}

/* v1.3 核心：观察设置页偏好写入。%orig 原样先调用（绝不改参数），
 * 再对目标 key 幂等补写到 com.snail.autovpnpref 域——保证本体/诊断读取口径一致。 */
%hook PSListController
- (void)setPreferenceValue:(id)value specifier:(id)spec {
    // 先原样执行系统写入（保留原行为，不改参数）
    %orig;
    if (!AVIsPrefsProcess()) return;
    NSString *key = AVSpecKey(spec);
    AVLog(@"SETHIT", [NSString stringWithFormat:@"key=%@ value=%@ cls=%@",
                      Brief(key), Brief(value), spec ? NSStringFromClass([spec class]) : @"(nil)"]);
    if (!IsTargetKey(key)) return;
    // 幂等补写到目标域（本体与诊断都读这个域）
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)kDomain);
    Boolean ok = CFPreferencesAppSynchronize((__bridge CFStringRef)kDomain);
    id verify = CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kDomain));
    AVLog(@"SETFIX", [NSString stringWithFormat:@"%@=%@ sync=%d verify=%@",
                      key, Brief(value), ok, Brief(verify)]);
}

- (id)readPreferenceValue:(id)spec {
    id r = %orig;
    if (AVIsPrefsProcess()) {
        NSString *key = AVSpecKey(spec);
        if (IsTargetKey(key))
            AVLog(@"READHIT", [NSString stringWithFormat:@"key=%@ value=%@", Brief(key), Brief(r)]);
    }
    return r;
}
%end

%ctor {
    avdiag_init();
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v1.3 loaded pid=%d bundle=%@", getpid(), bundle]);

    BOOL isPref = [bundle isEqualToString:@"com.apple.Preferences"];
    if (isPref) AVPreloadAltList();

    AVDumpPrefs(@"CTOR");

    static int token = 0;
    notify_register_dispatch([kNotifyName UTF8String], &token,
        dispatch_get_main_queue(), ^(int t) {
            AVLog(@"NOTIFY", @"darwin ReloadPrefs");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                    AVDumpPrefs(@"AFTER_TOGGLE");
                });
        });
}
