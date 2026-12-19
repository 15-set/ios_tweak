#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <notify.h>
#include <sys/stat.h>
#include <dirent.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <string.h>

/*
 * AutoVPNDiag v2.0 — 决定性 hook 诊断：全类扫 IMP 是否落进本体 __text。
 *
 * 【v2.0 为何推翻 v1.9 的 HOOKCHK】
 * v1.9 用 class_getInstanceMethod 查 UIApplication/UIStatusBarManager 等公开类 + 写死 selector，
 * 但本体是重度混淆破解版：类名随机化(rjccxwtxcgfdmhc...)、系统类引用走 objc_stubs 符号序号，
 * 目标 selector 挂在这些混淆/私有类上，公开类根本查不到 -> "no-methods-found" 是假阴性，不能定性。
 * v2.0 改法（决定性、不依赖任何类名猜测）：
 *   ① objc_getClassList 枚举 SpringBoard 全部已注册类（含本体混淆类）；
 *   ② 对每个类遍历 class_copyMethodList 的全部方法，取 IMP；
 *   ③ 统计 IMP 落进 AutoVPN.dylib __text 段的方法总数 = 本体 hook 安装数的直接证据；
 *   ④ 同时列出命中目标 selector（isUsingVPNConnection/setVPNActive:/vpnActiveForSpecifier:/
 *      setIndicatorVisible:... 等本体 __objc_methname 实证存在的）的具体 类+方法+IMP。
 * 判定：HOOKTOTAL=0 -> 本体 ctor 没装 hook（门控/加载问题）；>0 -> hook 已装（问题在运行条件内部）。
 * 本版纯诊断：不改偏好、不改门控、不动任何二进制。AUTHCHK 路径保留但已知探错层级，仅作历史参考。
 *
 *
 * 【为何推翻 v1.2~v1.8 全部落盘修复】
 * -15.log 铁证：v1.8 落盘完全正确（BODYREAD en=0 全程稳定、9 开关值全对、cfprefsd 显式
 * verify=0），但功能照样全无。证伪"偏好落盘是根因"。
 * 真方向：这是付费插件 1.0.8k 破解版，本体只注入 SpringBoard、用 MSHookMessageEx 装功能 hook，
 * 带反破解门控（dpkgInvalid/_availability_version_check/HAVOC_NOT_LICENSED）。授权/许可文件
 * 路径全是死路径 /var/jb/var/mobile/.../AutoVPN.activation|AutoVPN.license，隐根下 /var/jb 为空，
 * 授权过不了 -> 本体 ctor 不装 hook -> 所有按钮失效、VPN 交系统自连（关开关没用/注销又开/蓝点是系统图标）。
 * 另：v1.5 的 AVPathIsAutovpn 大小写不敏感匹配 "autovpn"，把 AutoVPN.activation/license 误判成
 * 偏好文件强改写成 plist，让授权拿到错误内容——v1.9 改为精确匹配 com.snail.autovpnpref。
 *
 * v1.9 修法（不动本体/设置页机器码）：
 *   ① AVPathIsPrefPlist 精确识别偏好；② AVDeadToReal 把 SpringBoard 里授权/license 死路径重定向
 *   到真实路径，让本体授权门控能读到文件；③ AUTHCHK 用 stat() 探授权文件死/真路径存在性；
 *   ④ HOOKCHK 读目标方法 IMP 判断本体 hook 装没装（决定性定性）。
 *
 * 以下为 v1.8 及更早的既有逻辑（保留）：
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

/* v1.9：偏好 plist 与授权/license 文件分开识别。
 * 旧 AVPathIsAutovpn 用大小写不敏感 "autovpn"，会把 AutoVPN.activation / AutoVPN.license
 * 误判成偏好文件、在 SpringBoard 强制改写成 kPrefPath，导致授权判定拿到错误内容。
 * 现在只用精确的 com.snail.autovpnpref 识别偏好，其它 snail/AutoVPN 文件走死路径重定向。 */
static BOOL AVPathIsPrefPlist(NSString *s) {
    return ([s rangeOfString:@"com.snail.autovpnpref" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

/* 死路径 -> 真实路径：兼容 /var/jb/var/mobile 与 /var/jb/Library 等所有 /var/jb 前缀 */
static NSString *AVDeadToReal(NSString *s) {
    if ([s hasPrefix:kDeadPrefix])
        return [kRealPrefix stringByAppendingString:[s substringFromIndex:kDeadPrefix.length]];
    if ([s hasPrefix:@"/var/jb/"])
        return [s substringFromIndex:[@"/var/jb" length]];
    return nil;
}

/*
 * 返回需要使用的最终读取路径；返回 nil 表示不做任何改动（直接 %orig 原路径）。
 *  - SpringBoard 偏好 plist  : 强制真实 kPrefPath + 记 body read（本体读取统一）
 *  - SpringBoard 授权/license: 死路径 -> 真实路径（v1.9 新，让本体授权门控能读到文件）
 *  - Preferences 所有死路径  : 死路径 -> 真实路径（保留 v1.4）
 */
static NSString *AVFinalReadPath(id path, BOOL *isBodyRead) {
    if (isBodyRead) *isBodyRead = NO;
    if (![path isKindOfClass:[NSString class]]) return nil;
    NSString *s = (NSString *)path;
    if (AVIsSpringBoard()) {
        if (AVPathIsPrefPlist(s)) {
            if (isBodyRead) *isBodyRead = YES;
            if (![s isEqualToString:kPrefPath]) return kPrefPath;
            return nil;
        }
        /* 授权/license/tweakhelper 死路径重定向（本体授权门控读这些） */
        NSString *real = AVDeadToReal(s);
        if (real && ([s rangeOfString:@"AutoVPN" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                     [s rangeOfString:@"snail" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            AVLog(@"AUTHCHK", [NSString stringWithFormat:@"readfix %@ -> %@", Brief(s), Brief(real)]);
            return real;
        }
        return nil;
    }
    if (AVIsPrefsProcess()) {
        NSString *real = AVDeadToReal(s);
        if (real) return real;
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

/* v1.9 决定性诊断：用 stat() 直接探测授权文件（绕开 Foundation hook，避免自我干扰）。
 * 输出每个候选路径 exists，判断本体授权门控读死路径还是真实路径、文件到底在不在。 */
static void AVAuthProbe(void) {
    NSArray *cands = @[
        @"/var/jb/var/mobile/Library/Caches/AutoVPN.activation",
        @"/var/mobile/Library/Caches/AutoVPN.activation",
        @"/var/jb/var/mobile/Library/Preferences/AutoVPN.license",
        @"/var/mobile/Library/Preferences/AutoVPN.license",
        @"/var/jb/var/mobile/Library/Preferences/com.snail.autovpn.license",
        @"/var/mobile/Library/Preferences/com.snail.autovpn.license",
        @"/var/mobile/Library/Caches/com.snail.tweakhelper.json",
    ];
    NSMutableArray *rep = [NSMutableArray array];
    for (NSString *p in cands) {
        struct stat st;
        BOOL ex = (stat([p fileSystemRepresentation], &st) == 0);
        [rep addObject:[NSString stringWithFormat:@"%@=%d", [p lastPathComponent], (int)ex]];
    }
    AVLog(@"AUTHCHK", [rep componentsJoinedByString:@" "]);
}

/* v2.0 决定性诊断：全类扫 IMP，判断本体 hook 到底装没装。
 * 不写死任何类名——枚举 SpringBoard 全部已注册类 + 遍历全部方法，
 * 凡 IMP 落在 AutoVPN.dylib __text 段内即为本体装的一条 hook。 */
static void AVHookProbe(NSString *phase) {
    /* 1) 定位本体 __TEXT 段的运行时地址范围（slide + vmaddr .. +vmsize） */
    uintptr_t textStart = 0, textEnd = 0;
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm || !strstr(nm, "AutoVPN.dylib")) continue;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!mh || mh->magic != MH_MAGIC_64) continue;
        uintptr_t slide = _dyld_get_image_vmaddr_slide(i);
        uint8_t *p = (uint8_t *)(mh + 1);
        for (uint32_t j = 0; j < mh->ncmds; j++) {
            struct load_command *lc = (struct load_command *)p;
            if (lc->cmd == LC_SEGMENT_64) {
                struct segment_command_64 *sg = (struct segment_command_64 *)p;
                if (strcmp(sg->segname, "__TEXT") == 0) {
                    textStart = slide + sg->vmaddr;
                    textEnd = textStart + sg->vmsize;
                }
            }
            p += lc->cmdsize;
        }
        break;
    }
    if (!textStart) {
        AVLog(@"HOOKCHK", [NSString stringWithFormat:@"%@ text=0 body-not-loaded, skip", phase]);
        return;
    }

    /* 2) 本体 __objc_methname 实证存在的目标 selector（VPN/indicator 功能） */
    NSSet *targetSel = [NSSet setWithObjects:
        @"isUsingVPNConnection", @"setVPNActive:", @"vpnActiveForSpecifier:",
        @"setIndicatorVisible:", @"setIndicatorVisible:allowStatusBarDelayForCameraApp:",
        @"_setIndicatorVisible:atLocation:", @"isIndicatorVisible", @"setIndicatorColor:",
        @"indicatorView", @"updateStatusBarItem:", nil];

    /* 3) 枚举全部已注册类，遍历全部实例方法，扫 IMP 是否落进本体 __text */
    unsigned int clsCount = objc_getClassList(NULL, 0);
    Class *clsBuf = (Class *)calloc(clsCount ? clsCount : 1, sizeof(Class));
    objc_getClassList(clsBuf, clsCount);

    NSUInteger totalHooks = 0;          // 落进 __text 的方法总数（本体 hook 安装数）
    NSUInteger scannedMethods = 0;      // 扫过的方法总数（证明扫描真实发生）
    NSMutableArray *hits = [NSMutableArray array];   // 命中目标 selector 的明细（上限 12）
    NSUInteger hitDetail = 0;

    for (unsigned int ci = 0; ci < clsCount; ci++) {
        Class c = clsBuf[ci];
        if (!c) continue;
        const char *cname = class_getName(c);
        unsigned int mCount = 0;
        Method *mlist = class_copyMethodList(c, &mCount);
        if (!mlist) continue;
        for (unsigned int mi = 0; mi < mCount; mi++) {
            Method m = mlist[mi];
            IMP imp = method_getImplementation(m);
            uintptr_t a = (uintptr_t)imp;
            scannedMethods++;
            if (a >= textStart && a < textEnd) {
                totalHooks++;
                SEL sel = method_getName(m);
                const char *sname = sel ? sel_getName(sel) : "?";
                NSString *sn = sname ? [NSString stringWithUTF8String:sname] : @"?";
                if ([targetSel containsObject:sn] && hitDetail < 12) {
                    [hits addObject:[NSString stringWithFormat:@"%s %@=%#lx",
                                     cname ? cname : "?", sn, (unsigned long)a]];
                    hitDetail++;
                }
            }
        }
        free(mlist);
    }
    free(clsBuf);

    /* 4) 输出决定性判定：HOOKTOTAL=0 -> 本体没装 hook；>0 -> 已装 */
    NSString *detail = hits.count ? [hits componentsJoinedByString:@"; "] : @"no-target-sel-hit";
    AVLog(@"HOOKCHK", [NSString stringWithFormat:
        @"%@ text=%#lx-%#lx classes=%u methods=%lu HOOKTOTAL=%lu detail=%@",
        phase, (unsigned long)textStart, (unsigned long)textEnd, clsCount,
        (unsigned long)scannedMethods, (unsigned long)totalHooks, detail]);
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

/* v1.9：授权/license 文本可能用 NSString 读；同样做死路径重定向，覆盖授权门控全路径 */
%hook NSString
+ (id)stringWithContentsOfFile:(NSString *)path encoding:(NSStringEncoding)enc error:(NSError **)err {
    NSString *final = AVFinalReadPath(path, NULL);
    if (final) {
        AVLog(@"PATHFIX", [NSString stringWithFormat:@"%@ -> %@", Brief(path), Brief(final)]);
        return %orig(final, enc, err);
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
    AVLog(@"CTOR", [NSString stringWithFormat:@"AutoVPNDiag v2.0 loaded pid=%d bundle=%@", getpid(), bundle]);

    /* v2.0 决定性诊断：授权文件存在性 + 本体 hook 是否安装。只探测，不写任何东西。
     * ctor 时机很早，我的 dylib 可能先于本体加载 -> EARLY 快照可能是 0（假阴性）；
     * 延后 3s 再扫一次 LATE，对比 EARLY/LATE 区分"真没装"与"本体 ctor 延迟装"。 */
    AVAuthProbe();
    if (AVIsSpringBoard()) {
        AVHookProbe(@"EARLY");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                AVHookProbe(@"LATE");
            });
    }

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
