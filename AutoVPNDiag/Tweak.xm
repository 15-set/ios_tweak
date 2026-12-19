#import <Foundation/Foundation.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>

/*
 * AutoVPNDiag v1.4 — rootless 死路径重定向 + 只读诊断。
 *
 * 根因（由 -8.log + 静态逆向实证）：
 *   设置页 AVPRootListController 硬编码写入
 *     /var/jb/var/mobile/Library/Preferences/com.snail.autovpnpref.plist
 *   隐根(RootHide)下 /var/jb 为空 → 写不进；本体从 specifier defaults 域读
 *     /var/mobile/Library/Preferences/com.snail.autovpnpref.plist
 *   路径口径割裂 → isEnabled 从不落到本体读的地方 → 注销后回默认 true(开)、圆点关不掉。
 *
 * 修法（不动任何二进制机器码，无黑屏风险）：
 *   在 com.apple.Preferences 进程 hook Foundation 文件读写，把死路径前缀
 *     /var/jb/var/mobile  ->  /var/mobile
 *   让设置页所有偏好写入落到本体读取的真实路径，一处修复全局生效。
 *
 * v1.1 教训：hook 里绝不用 performSelector:@selector(identifier) / @try@catch（异常展开破坏参数）。
 * v1.3 教训：hook 基类 PSListController 无效（设置页 AVPRootListController 自己重写）→ 改 hook 文件层。
 *
 * 诊断串：
 *   PATHFIX : 死路径 -> 真实路径的重定向动作（验证修复生效）
 *   CFPREF/PLIST/IMAGE/AFTER_TOGGLE/ALTLIST : 沿用 v1.2 只读快照
 */
static NSString *const kDiagLog   = @"/var/mobile/Library/Preferences/com.king.autovpndiag.log";
static NSString *const kNotifyName = @"com.snail.autovpnpref/ReloadPrefs";
static NSString *const kDomain    = @"com.snail.autovpnpref";
static NSString *const kPrefPath  = @"/var/mobile/Library/Preferences/com.snail.autovpnpref.plist";
static NSString *const kDeadPrefix = @"/var/jb/var/mobile";
static NSString *const kRealPrefix = @"/var/mobile";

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
    return s.length > 180 ? [[s substringToIndex:180] stringByAppendingString:@"..."] : s;
}

static BOOL AVIsPrefsProcess(void) {
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    return [bundle isEqualToString:@"com.apple.Preferences"];
}

/* 核心：死路径 -> 真实路径。只处理 /var/jb/var/mobile 前缀，其它一律原样返回。 */
static id AVFixPath(id path) {
    if (![path isKindOfClass:[NSString class]]) return path;
    NSString *s = (NSString *)path;
    if ([s hasPrefix:kDeadPrefix]) {
        NSString *fixed = [kRealPrefix stringByAppendingString:[s substringFromIndex:kDeadPrefix.length]];
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(s), Brief(fixed)]);
        return fixed;
    }
    return path;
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
        void *h = dlopen([p fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
        if (h) { AVLog(@"ALTLIST", [NSString stringWithFormat:@"DLOADED %@", p]); ok = YES; break; }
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

/* ===== 路径重定向 hook（仅 com.apple.Preferences 进程生效，避免影响 SpringBoard 全局） ===== */

%hook NSDictionary
+ (id)dictionaryWithContentsOfFile:(NSString *)path {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path));
    return %orig;
}
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path), atomically);
    return %orig;
}
%end

%hook NSMutableDictionary
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path), atomically);
    return %orig;
}
%end

%hook NSData
+ (id)dataWithContentsOfFile:(NSString *)path {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path));
    return %orig;
}
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path), atomically);
    return %orig;
}
%end

%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)path {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path));
    return %orig;
}
- (BOOL)createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary *)attr {
    if (AVIsPrefsProcess()) return %orig(AVFixPath(path), data, attr);
    return %orig;
}
%end

%ctor {
    avdiag_init();
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v1.4 loaded pid=%d bundle=%@", getpid(), bundle]);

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
