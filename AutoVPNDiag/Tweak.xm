#import <Foundation/Foundation.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>

/*
 * AutoVPNDiag v1.5 — 本体进程(SpringBoard)偏好读取统一到真实 plist。
 *
 * v1.4 遗留根因（由 -11.log 实证）：
 *   设置页把 isEnabledIndicator=0 写进真实路径
 *     /var/mobile/Library/Preferences/com.snail.autovpnpref.plist   (日志 PLIST 证实)
 *   但本体 AutoVPN.dylib 在 SpringBoard 进程用 dictionaryWithContentsOfFile: 直接读文件，
 *   路径运行时拼，落在死路径 /var/jb/var/mobile/... (日志 SNAP exists=0) -> 读到 nil ->
 *   用 Root.plist 默认 true -> 圆点跟随 VPN 连接状态、开关按了不生效。
 *   v1.4 的 PATHFIX 只在 com.apple.Preferences 进程生效，本体进程没覆盖。
 *
 * v1.5 修法（不动任何二进制机器码，无黑屏风险）：
 *   1) 重定向扩展到 SpringBoard：本体读任何 autovpn 相关 plist，强制读真实路径 kPrefPath。
 *   2) 保留设置页 v1.4 行为：所有 /var/jb/var/mobile 死路径 -> /var/mobile 真实路径。
 *   3) 新增 BODYREAD 诊断：记录本体读取的原路径 / 最终路径 / 读到的 isEnabledIndicator 值，
 *      一次装机即可确认本体是否读到 isEnabledIndicator=0。
 *
 * 铁律沿用：hook 里不用 performSelector / @try@catch；%orig 参数只在确认是 NSString 时替换；
 *   AVLog 用 fopen 直写，不触发任何被 hook 的 Foundation 文件方法（无重入死锁）。
 *
 * 诊断串：
 *   BODYREAD : SpringBoard 进程 autovpn plist 读取（原路径->最终路径->isEnabledIndicator 值）
 *   PATHFIX  : 死路径 -> 真实路径的重定向动作
 *   CFPREF/PLIST/IMAGE/AFTER_TOGGLE/ALTLIST : 沿用只读快照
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

static NSString *AVBundle(void) {
    return [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
}

static BOOL AVIsPrefsProcess(void) {
    return [AVBundle() isEqualToString:@"com.apple.Preferences"];
}

static BOOL AVIsSpringBoard(void) {
    return [AVBundle() isEqualToString:@"com.apple.springboard"];
}

static BOOL AVPathIsAutovpn(NSString *s) {
    return ([s rangeOfString:@"autovpn" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

/*
 * 返回需要使用的最终读取路径；返回 nil 表示不做任何改动（直接 %orig 原路径）。
 *  - SpringBoard + autovpn plist : 强制真实 kPrefPath（本体读取统一）
 *  - Preferences + 死路径前缀    : 死路径 -> 真实路径（保留 v1.4）
 *  - 其它                         : 不改
 */
static NSString *AVFinalReadPath(id path, BOOL *isBodyRead) {
    if (isBodyRead) *isBodyRead = NO;
    if (![path isKindOfClass:[NSString class]]) return nil;
    NSString *s = (NSString *)path;
    if (AVIsSpringBoard()) {
        if (AVPathIsAutovpn(s)) {
            if (isBodyRead) *isBodyRead = YES;
            if (![s isEqualToString:kPrefPath]) return kPrefPath;
            return nil; // 已是真实路径，原样读即可（仍记为 body read）
        }
        return nil; // SpringBoard 读非 autovpn 文件一律不碰
    }
    if (AVIsPrefsProcess() && [s hasPrefix:kDeadPrefix]) {
        return [kRealPrefix stringByAppendingString:[s substringFromIndex:kDeadPrefix.length]];
    }
    return nil;
}

/* 记录本体读取结果（在 %orig 之后调用，不触发递归） */
static void AVLogBodyRead(id origPath, NSString *finalPath, id result) {
    id ind = nil;
    if ([result isKindOfClass:[NSDictionary class]]) {
        ind = [(NSDictionary *)result objectForKey:@"isEnabledIndicator"];
    }
    AVLog(@"BODYREAD", [NSString stringWithFormat:@"%@ -> %@ ind=%@",
                        Brief(origPath), Brief(finalPath ?: origPath), Brief(ind)]);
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

/* ===== 文件读取 hook：SpringBoard 本体 autovpn 读取统一到真实 plist；Preferences 保留 v1.4 ===== */

%hook NSDictionary
+ (id)dictionaryWithContentsOfFile:(NSString *)path {
    BOOL body = NO;
    NSString *final = AVFinalReadPath(path, &body);
    if (final) {
        id r = %orig(final);
        if (body) AVLogBodyRead(path, final, r);
        else AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(final)]);
        return r;
    }
    if (body) {
        id r = %orig;
        AVLogBodyRead(path, nil, r);
        return r;
    }
    return %orig;
}
%end

%hook NSData
+ (id)dataWithContentsOfFile:(NSString *)path {
    BOOL body = NO;
    NSString *final = AVFinalReadPath(path, &body);
    if (final) {
        id r = %orig(final);
        if (body) AVLogBodyRead(path, final, nil);
        else AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(final)]);
        return r;
    }
    return %orig;
}
%end

/* 写入仍只在设置页进程重定向（本体不写偏好 plist，避免全局副作用） */
%hook NSMutableDictionary
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess() && [path isKindOfClass:[NSString class]] &&
        [path hasPrefix:kDeadPrefix]) {
        NSString *fixed = [kRealPrefix stringByAppendingString:[path substringFromIndex:kDeadPrefix.length]];
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(fixed)]);
        return %orig(fixed, atomically);
    }
    return %orig;
}
%end

%hook NSDictionary
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess() && [path isKindOfClass:[NSString class]] &&
        [path hasPrefix:kDeadPrefix]) {
        NSString *fixed = [kRealPrefix stringByAppendingString:[path substringFromIndex:kDeadPrefix.length]];
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(fixed)]);
        return %orig(fixed, atomically);
    }
    return %orig;
}
%end

%hook NSData
- (BOOL)writeToFile:(NSString *)path atomically:(BOOL)atomically {
    if (AVIsPrefsProcess() && [path isKindOfClass:[NSString class]] &&
        [path hasPrefix:kDeadPrefix]) {
        NSString *fixed = [kRealPrefix stringByAppendingString:[path substringFromIndex:kDeadPrefix.length]];
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(fixed)]);
        return %orig(fixed, atomically);
    }
    return %orig;
}
%end

%hook NSFileManager
- (BOOL)fileExistsAtPath:(NSString *)path {
    BOOL body = NO;
    NSString *final = AVFinalReadPath(path, &body);
    if (final) return %orig(final);
    return %orig;
}
- (BOOL)createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary *)attr {
    if (AVIsPrefsProcess() && [path isKindOfClass:[NSString class]] &&
        [path hasPrefix:kDeadPrefix]) {
        NSString *fixed = [kRealPrefix stringByAppendingString:[path substringFromIndex:kDeadPrefix.length]];
        return %orig(fixed, data, attr);
    }
    return %orig;
}
%end

%ctor {
    avdiag_init();
    NSString *bundle = AVBundle();
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v1.5 loaded pid=%d bundle=%@", getpid(), bundle]);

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
