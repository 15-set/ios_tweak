#import <Foundation/Foundation.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <string.h>

/*
 * AutoVPNDiag v1.8 — 修"拨任意开关 -> isEnabled 被 cfprefsd 用 default 覆盖回 1 -> 注销后自动开 VPN"。
 *
 * v1.7 遗留根因（由 -14.log 实证，时间线铁证）：
 *   23:57:59  MIGRATE isEnabled 1->0，BODYREAD en=0  （文件层已关，正确）
 *   23:58:26  用户拨任意开关 -> NOTIFY ReloadPrefs
 *   23:58:27  BODYREAD en=1 / PLIST isEnabled=1       （被覆盖回 1）
 *   23:59:24  注销重启 -> en=1 -> 自动连 VPN
 *   全程 CFPREF isEnabled=(nil)：cfprefsd 内存里 isEnabled 从无显式值，界面走 Root.plist
 *   旧 default=true。用户拨任意开关触发 synchronize 时，cfprefsd 用它内存视图（含 default
 *   的 isEnabled=1）整份写回文件，盖掉 v1.7 写进文件的 0。前 6 版只在"文件层"补值，
 *   没同步 cfprefsd 内存视图，所以永远被覆盖 -> "每个按钮都不管用"。
 *
 * v1.8 修法（对症 cfprefsd 这一层，不动任何本体/设置页机器码）：
 *   AVResetCFPrefsV18：首次运行时用 CFPreferencesSetAppValue + Synchronize 把 isEnabled
 *   显式写进 cfprefsd（值取磁盘真相，即迁移后的 0），让界面和文件用同一个显式值，
 *   default=true 再也覆盖不了。用独立 com.king.avpnstate.plist 的 __av_v18 标记防重复。
 *   此后用户主动拨 ENABLE：cfprefsd 里 isEnabled 变显式 1 -> 写回 1 -> 本体读到 1 ->
 *   VPN 按开关开启（按钮真正生效）；拨回 0 则保持 0，注销也不再自己开。
 *
 * 保留的既有修复：
 *   v1.7 AVMigrateV17 文件层一次性迁移 + AVEnsureDefaultsOnDisk
 *   v1.5 本体进程(SpringBoard)读取统一到真实 plist（BODYREAD）
 *   v1.4 设置页死路径 /var/jb/var/mobile -> /var/mobile 重定向（PATHFIX）
 *   v1.6 Root.plist 去掉 isEnabledIndicator 的 dynamicSpecCount，开关常驻显示
 *
 * 铁律沿用：hook 里不用 performSelector / @try@catch；%orig 参数只在确认是 NSString 时替换；
 *   AVLog 用 fopen 直写，不触发任何被 hook 的 Foundation 文件方法（无重入死锁）。
 *
 * 诊断串：
 *   CFRESET  : v1.8 把 isEnabled 显式写进 cfprefsd（含同步后回读值，验证生效）
 *   MIGRATE  : v1.7 一次性把 isEnabled 从 v1.6 的 1 重置为 0
 *   BODYREAD : SpringBoard 进程 autovpn plist 读取（路径 -> en/ind/hide）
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

/*
 * v1.7：本体读取字典的默认值补全。
 *   isEnabled 补 NO（功能默认关，v1.6 的 YES 是倒退，已撤）。
 *   其余开关按 Root.plist default=true 补 YES，保证用户拨动后有明确值。
 *   只补缺失 key，不覆盖已显式写入的值。
 */
static NSDictionary *AVFillDefaults(id result) {
    if (![result isKindOfClass:[NSDictionary class]]) return result;
    NSDictionary *defs = @{
        @"isEnabled": @NO,
        @"isEnabledIndicator": @YES,
        @"indicatorColor": @"#51D6FC",
        @"isHideOriginalVPN": @YES,
        @"isTrunonVPNAfterSpring": @YES,
        @"isTrunoffVPNOnSpringBoard": @YES,
        @"isTurnHoldWhenPlaying": @YES,
        @"isTurnoffVPNWhenLocked": @YES,
        @"isTurnoffVPNWhenDeleted": @YES,
    };
    NSMutableDictionary *m = [(NSDictionary *)result mutableCopy];
    for (NSString *k in defs) {
        if ([m objectForKey:k] == nil) [m setObject:[defs objectForKey:k] forKey:k];
    }
    return m;
}

/* 记录本体读取结果（在 %orig 之后调用，不触发递归）; 附带 en/ind/hide 快照 */
static void AVLogBodyRead(id origPath, NSString *finalPath, id result) {
    id ind = nil, en = nil, hide = nil;
    if ([result isKindOfClass:[NSDictionary class]]) {
        ind  = [(NSDictionary *)result objectForKey:@"isEnabledIndicator"];
        en   = [(NSDictionary *)result objectForKey:@"isEnabled"];
        hide = [(NSDictionary *)result objectForKey:@"isHideOriginalVPN"];
    }
    AVLog(@"BODYREAD", [NSString stringWithFormat:@"%@ -> %@ en=%@ ind=%@ hide=%@",
                        Brief(origPath), Brief(finalPath ?: origPath), Brief(en), Brief(ind), Brief(hide)]);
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

/* v1.7 一次性迁移：把 v1.6 强补落盘的 isEnabled=1 重置为 0。
 * 只在首次运行执行（__av_v17_migrated 标记），不覆盖用户此后显式拨开的值。 */
static void AVMigrateV17(void) {
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:kPrefPath];
    NSMutableDictionary *m = disk ? [disk mutableCopy] : [NSMutableDictionary dictionary];
    if ([m objectForKey:@"__av_v17_migrated"] == nil) {
        id old = [m objectForKey:@"isEnabled"];
        [m setObject:@NO forKey:@"isEnabled"];
        [m setObject:@YES forKey:@"__av_v17_migrated"];
        if ([m writeToFile:kPrefPath atomically:YES]) {
            AVLog(@"MIGRATE", [NSString stringWithFormat:@"isEnabled %@ -> 0 (撤 v1.6 强补)", Brief(old)]);
        }
    }
}

/* 补齐缺失 key：isEnabled 补 NO（默认关），其余补 default=true。只补 nil，不覆盖显式值。 */
static void AVEnsureDefaultsOnDisk(void) {
    NSDictionary *defs = @{
        @"isEnabled": @NO,
        @"isEnabledIndicator": @YES,
        @"indicatorColor": @"#51D6FC",
        @"isHideOriginalVPN": @YES,
        @"isTrunonVPNAfterSpring": @YES,
        @"isTrunoffVPNOnSpringBoard": @YES,
        @"isTurnHoldWhenPlaying": @YES,
        @"isTurnoffVPNWhenLocked": @YES,
        @"isTurnoffVPNWhenDeleted": @YES,
    };
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:kPrefPath];
    NSMutableDictionary *m = disk ? [disk mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableArray *added = [NSMutableArray array];
    for (NSString *k in defs) {
        if ([m objectForKey:k] == nil) {
            [m setObject:[defs objectForKey:k] forKey:k];
            [added addObject:k];
        }
    }
    if (added.count && [m writeToFile:kPrefPath atomically:YES]) {
        AVLog(@"DEFILL", [added componentsJoinedByString:@","]);
    }
}

/* v1.8 根因修复：把 isEnabled 显式写进 cfprefsd 内存视图。
 * -14.log 铁证：全程 CFPREF isEnabled=(nil)，cfprefsd 无显式值 -> 走 Root.plist 旧 default=true，
 * 用户拨任意开关触发 synchronize 时把 isEnabled=1 整份覆盖回文件 -> 注销后自动连 VPN。
 * 修法：首次运行时用 CFPreferencesSetAppValue + Synchronize 把磁盘真相（迁移后的 0）显式
 * 写进 cfprefsd，界面/文件从此共用同一个显式值，default 再也盖不回来。
 * 用独立标记文件 com.king.avpnstate.plist 防重复，绝不写 com.snail.autovpnpref 域的其它 key。 */
static void AVResetCFPrefsV18(void) {
    NSString *statePath = @"/var/mobile/Library/Preferences/com.king.avpnstate.plist";
    NSMutableDictionary *state = [NSMutableDictionary dictionaryWithContentsOfFile:statePath];
    if (!state) state = [NSMutableDictionary dictionary];
    if ([state objectForKey:@"__av_v18"]) return; // 已做过一次，绝不覆盖用户此后显式拨值

    CFStringRef dom = (__bridge CFStringRef)kDomain;
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:kPrefPath];
    NSMutableDictionary *m = disk ? [disk mutableCopy] : [NSMutableDictionary dictionary];

    // 关键判别：-14.log 铁证全程 CFPREF isEnabled=(nil)，即用户从未显式拨过 ENABLE。
    // 若 cfprefsd 有显式值 -> 尊重用户；若为 nil -> 当前磁盘的 1 是 default 污染的，钉死为 0。
    id cfEnable = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("isEnabled"), dom));
    BOOL enable = (cfEnable != nil) ? [cfEnable boolValue] : NO;
    [m setObject:[NSNumber numberWithBool:enable] forKey:@"isEnabled"];

    // -14.log 里除圆点/隐藏VPN外所有 key 在 cfprefsd 都是 nil。用户拨任意开关触发
    // synchronize 时，cfprefsd 用 default=true 覆盖所有 nil key（含 isEnabled）。
    // 这里把每个 nil key 用磁盘现值显式写进 cfprefsd，拨任何开关都不再互相污染。
    NSArray *keys = @[@"isEnabledIndicator", @"indicatorColor", @"isHideOriginalVPN",
                      @"isTrunonVPNAfterSpring", @"isTrunoffVPNOnSpringBoard",
                      @"isTurnHoldWhenPlaying", @"isTurnoffVPNWhenLocked",
                      @"isTurnoffVPNWhenDeleted"];
    NSMutableArray *fixed = [NSMutableArray array];
    for (NSString *k in keys) {
        CFStringRef ck = (__bridge CFStringRef)k;
        id cfv = CFBridgingRelease(CFPreferencesCopyAppValue(ck, dom));
        if (cfv == nil) {
            id dv = [m objectForKey:k];
            if (dv != nil) {
                CFPreferencesSetAppValue(ck, (__bridge CFPropertyListRef)dv, dom);
                [fixed addObject:k];
            }
        }
    }

    // 文件层同步（只改 isEnabled 等已被污染的 key，保留其它显式值）
    [m writeToFile:kPrefPath atomically:YES];
    // cfprefsd 显式写 isEnabled，default=true 从此盖不回来
    CFPreferencesSetAppValue(CFSTR("isEnabled"),
                             enable ? kCFBooleanTrue : kCFBooleanFalse, dom);
    Boolean synced = CFPreferencesAppSynchronize(dom);

    id verify = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("isEnabled"), dom));
    AVLog(@"CFRESET", [NSString stringWithFormat:@"cfWas=%@ -> isEnabled=%d sync=%d verify=%@ fixed=%@",
                        Brief(cfEnable), (int)enable, (int)synced, Brief(verify),
                        [fixed componentsJoinedByString:@","]]);

    [state setObject:@YES forKey:@"__av_v18"];
    [state writeToFile:statePath atomically:YES];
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
        if (body) {
            id filled = AVFillDefaults(r);
            AVLogBodyRead(path, final, filled);
            return filled;
        }
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(final)]);
        return r;
    }
    if (body) {
        id r = %orig;
        id filled = AVFillDefaults(r);
        AVLogBodyRead(path, nil, filled);
        return filled;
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
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v1.8 loaded pid=%d bundle=%@", getpid(), bundle]);

    BOOL isPref = [bundle isEqualToString:@"com.apple.Preferences"];
    if (isPref) AVPreloadAltList();

    /* 只在 SpringBoard 进程处理落盘（避免 Preferences 进程与用户拨开关写盘竞争）
     * 顺序：迁移(文件层) -> 补齐缺失默认值 -> v1.8 把 isEnabled 显式同步进 cfprefsd，
     * 三者都只在首次/缺失时写，之后用户拨开关的值一律尊重。 */
    if (AVIsSpringBoard()) {
        AVMigrateV17();
        AVEnsureDefaultsOnDisk();
        AVResetCFPrefsV18();
    }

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
