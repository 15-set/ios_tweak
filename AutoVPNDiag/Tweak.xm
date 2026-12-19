#import <Foundation/Foundation.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>

/*
 * AutoVPNDiag — 自包含只读诊断 tweak
 * 目的：定位「改设置不管用」。注入 Preferences + springboard，记录
 *   com.snail.autovpnpref 偏好域读写、ReloadPrefs Darwin 通知、偏好 plist 快照。
 * 约束：事件驱动无 timer；非目标 key/domain 直接 %orig；同值 2 秒去重；
 *       只 hook 确实存在的方法，不 hook 混淆类，不写别家 plist。
 */

static NSString *const kDiagLog     = @"/var/mobile/Library/Preferences/com.king.autovpndiag.log";
static NSString *const kNotifyName  = @"com.snail.autovpnpref/ReloadPrefs";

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
    if (sLast.count > 256) [sLast removeAllObjects]; // 内存上限

    NSString *line = [NSString stringWithFormat:@"[%@] %@ %@\n",
                      [sFmt stringFromDate:[NSDate date]], tag, msg];
    FILE *f = fopen([kDiagLog fileSystemRepresentation], "a");
    if (f) { fputs([line UTF8String], f); fclose(f); }
}

/*
 * 预加载 AltList.framework：AutoVPNPref 依赖 @rpath/AltList.framework/AltList，
 * 但它没有 LC_RPATH，隐根下 dyld 只找 /var/jb/... 找不到。
 * 解法：在 Preferences 进程里提前 dlopen AppList 的 AltList（从所有候选路径枚举），
 * 一旦 AltList 已在内存且已注册，AutoVPNPref 加载时 dyld 直接复用，不再搜路径。
 * 不改 AutoVPNPref 二进制/签名，零风险。
 */
static void AVPreloadAltList(void) {
    NSMutableArray *cands = [NSMutableArray array];
    // 1) rootless 兼容层标准路径
    [cands addObject:@"/var/jb/Library/Frameworks/AltList.framework/AltList"];
    [cands addObject:@"/var/jb/usr/lib/AltList.framework/AltList"];
    // 2) 枚举 jbroot 随机路径（RootHide 隐根）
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
        AVLog(@"ALTLIST", [NSString stringWithFormat:@"cand %@ exists=%d", p, exists]);
        if (!exists) continue;
        void *h = dlopen([p fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            AVLog(@"ALTLIST", [NSString stringWithFormat:@"DLOADED %@", p]);
            ok = YES;
            break;
        } else {
            const char *err = dlerror();
            AVLog(@"ALTLIST", [NSString stringWithFormat:@"FAIL %@ err=%s",
                               p, err ? err : "?"]);
        }
    }
    AVLog(@"ALTLIST", [NSString stringWithFormat:@"preload result=%d", ok]);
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

static NSString *Brief(id obj) {
    if (!obj) return @"(nil)";
    NSString *s = [obj description];
    return s.length > 120 ? [[s substringToIndex:120] stringByAppendingString:@"..."] : s;
}

%ctor {
    avdiag_init();
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v1.1 loaded pid=%d bundle=%@", getpid(), bundle]);

    // 只在 Preferences 进程预加载 AltList（设置页宿主）
    if ([bundle isEqualToString:@"com.apple.Preferences"]) {
        AVPreloadAltList();
    }

    // 偏好 plist 快照：真实路径 vs rootless 路径存在性（只读 stat）
    NSArray *cands = @[
        @"/var/mobile/Library/Preferences/com.snail.autovpnpref.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.snail.autovpnpref.plist",
        @"/var/mobile/Library/Preferences/com.snail.autovpn.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.snail.autovpn.plist",
        @"/var/jb/var/mobile/Library/Caches/AutoVPN.activation"
    ];
    for (NSString *p in cands) {
        struct stat st;
        BOOL real = (stat([p fileSystemRepresentation], &st) == 0);
        AVLog(@"SNAP", [NSString stringWithFormat:@"%@ exists=%d", p, real]);
    }

    // Darwin 通知监听（全局，事件驱动）
    static int token = 0;
    notify_register_dispatch([kNotifyName UTF8String], &token,
        dispatch_get_main_queue(), ^(int t) {
            AVLog(@"NOTIFY", @"darwin ReloadPrefs");
        });
}

#pragma mark - NSUserDefaults 读写（公开类，安全）

%hook NSUserDefaults
- (void)setObject:(id)value forKey:(NSString *)key {
    if (IsTargetKey(key))
        AVLog(@"PREF_SET", [NSString stringWithFormat:@"NSUD key=%@ val=%@", key, Brief(value)]);
    %orig;
}
- (void)setBool:(BOOL)value forKey:(NSString *)key {
    if (IsTargetKey(key))
        AVLog(@"PREF_SET", [NSString stringWithFormat:@"NSUD bool key=%@ val=%d", key, value]);
    %orig;
}
- (id)objectForKey:(NSString *)key {
    id r = %orig;
    if (IsTargetKey(key))
        AVLog(@"PREF_GET", [NSString stringWithFormat:@"NSUD key=%@ val=%@", key, Brief(r)]);
    return r;
}
- (BOOL)boolForKey:(NSString *)key {
    BOOL r = %orig;
    if (IsTargetKey(key))
        AVLog(@"PREF_GET", [NSString stringWithFormat:@"NSUD bool key=%@ val=%d", key, r]);
    return r;
}
%end

#pragma mark - PSListController（设置页 specifier 读写）

// 只声明方法签名供 hook，父类用 NSObject 避免依赖 UIKit 头（UIViewController 未 import）
@interface PSListController : NSObject
- (void)setPreferenceValue:(id)value specifier:(id)specifier;
- (id)readPreferenceValue:(id)specifier;
@end

%hook PSListController
- (void)setPreferenceValue:(id)value specifier:(id)specifier {
    id key = nil;
    @try { key = [specifier performSelector:@selector(identifier)]; } @catch (...) {}
    if (IsTargetKey(key))
        AVLog(@"PREF_SET", [NSString stringWithFormat:@"SPEC key=%@ val=%@", key, Brief(value)]);
    %orig;
}
- (id)readPreferenceValue:(id)specifier {
    id r = %orig;
    id key = nil;
    @try { key = [specifier performSelector:@selector(identifier)]; } @catch (...) {}
    if (IsTargetKey(key))
        AVLog(@"PREF_GET", [NSString stringWithFormat:@"SPEC key=%@ val=%@", key, Brief(r)]);
    return r;
}
%end

#pragma mark - NSNotificationCenter post（公开类，安全）

%hook NSNotificationCenter
- (void)postNotificationName:(NSString *)name object:(id)obj userInfo:(NSDictionary *)info {
    if ([name hasPrefix:@"com.snail.autovpn"])
        AVLog(@"NOTIFY", [NSString stringWithFormat:@"post name=%@ obj=%@", name, Brief(obj)]);
    %orig;
}
%end
