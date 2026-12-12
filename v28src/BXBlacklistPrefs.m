/*
 * BXBlacklistPrefs —— 黑名单页面（自带 PreferenceBundle 版）
 *
 * 为什么要有这个文件：黑名单页原先是主 dylib 在运行时 patch 设置里的
 * BottomxAppListController 得来的，这条路要求「设置进程被越狱注入」。
 * roothide + 多巴胺 的现场日志里一条 bundle=com.apple.Preferences 都没有，
 * 说明设置进程没被注入，页面永远挂不上。
 *
 * PreferenceLoader 打开子页时是自己 dlopen 面板 bundle 的（面板能显示就说明
 * 这条路是通的），所以把这个页面做成独立的 PreferenceBundle，
 * 不再依赖任何注入。Root.plist 里那条入口用
 *   bundle = BXBlacklistPrefs, detail = BXBLListController, isController = 1
 * 指过来即可。
 *
 * 不 import <Preferences/...>，父类与 PSSpecifier 全部自己声明最小接口：
 * 构建机上没有 Preferences 的 tbd，链接用 -undefined dynamic_lookup，
 * 运行时用的还是设置进程里真实的那个类。
 */

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <dlfcn.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* ---------- 最小接口声明 ---------- */

@interface PSSpecifier : NSObject
+ (PSSpecifier *)preferenceSpecifierNamed:(NSString *)name
                                   target:(id)target
                                      set:(SEL)set
                                      get:(SEL)get
                                   detail:(id)detail
                                     cell:(Class)cell
                                     edit:(Class)edit;
+ (PSSpecifier *)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)property forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (void)setSpecifiers:(id)specifiers;
- (void)reloadSpecifiers;
- (void)loadSpecifiers;
@end

/* ---------- 常量 ---------- */

static NSString *const kBXBLDomain = @"com.colorblack.bottomx";
static NSString *const kBXBLBuild = @"0.4.16.24";
static NSString *const kBXBLNotify = @"com.colorblack.bottomx.settings.changed";
/* 系统 App 分组默认折叠：一屏屏翻太累，先看第三方，要调系统 App 再展开。 */
static const NSUInteger kBXBLSystemPreview = 40;

static BOOL sBXBLExpandSystem = NO;

#pragma mark - 日志

/* 和手势那边共用同一份日志文件，排查时不用两边对照。
 * 写两个路径：沙箱进程只允许其中一个，能写进去哪个就写哪个。 */
static void BXBLLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [blacklist-page] %@\n",
                          [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in @[@"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
                                 @"/var/mobile/Media/BXEdgeSwipeBack.log"]) {
            @try {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (!fh) {
                    [[NSFileManager defaultManager] createFileAtPath:path
                                                            contents:nil attributes:nil];
                    fh = [NSFileHandle fileHandleForWritingAtPath:path];
                }
                if (fh) {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                    [fh closeFile];
                }
            } @catch (NSException *e) { /* 这个路径写不了，试下一个 */ }
        }
    } @catch (NSException *e) { /* ignore */ }
}

#pragma mark - 偏好读写（和主 dylib 的 BXLoadBlockPrefs 同一个域、同一套键）

static NSArray *BXBLReadIDs(NSString *key) {
    id raw = nil;
    @try {
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)kBXBLDomain);
        raw = CFBridgingRelease(v);
    } @catch (NSException *e) { /* ignore */ }
    if (!raw) {
        raw = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXBLDomain][key];
    }
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)raw)
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
    } else if ([raw isKindOfClass:[NSSet class]]) {
        for (id item in (NSSet *)raw)
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
    } else if ([raw isKindOfClass:[NSString class]]) {
        for (NSString *part in [(NSString *)raw
                componentsSeparatedByCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@",;\n "]]) {
            if (part.length) [out addObject:part];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXBLWriteIDs(NSString *key, NSArray *ids) {
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)ids,
                                 (__bridge CFStringRef)kBXBLDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kBXBLDomain);
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"cfprefs write failed %@ %@", key, [e reason] ?: @"?"]);
    }
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *d = [[ud persistentDomainForName:kBXBLDomain] mutableCopy]
                              ?: [NSMutableDictionary dictionary];
        d[key] = ids;
        [ud setPersistentDomain:d forName:kBXBLDomain];
        [ud synchronize];
    } @catch (NSException *e) { /* ignore */ }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kBXBLNotify, NULL, NULL, YES);
}

static BOOL BXBLIsSystemBundle(NSString *bid) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return YES;
    return [bid hasPrefix:@"com.apple."];
}

/* 和 Tweak.xm 的 BXComputeBlocked 完全一致的三级判定，
 * 页面显示的状态就是手势实际生效的状态。 */
static BOOL BXBLBlocked(NSString *bid, NSArray *black, NSArray *white) {
    if ([white containsObject:bid]) return NO;
    if ([black containsObject:bid]) return YES;
    return BXBLIsSystemBundle(bid);
}

#pragma mark - App 枚举（四个来源合并去重）

static NSUInteger sBXBLCountLS = 0, sBXBLCountSys = 0, sBXBLCountScan = 0, sBXBLCountURL = 0;
static NSDictionary *sBXBLScanCache = nil;

static void BXBLAddApp(NSMutableDictionary *byId, NSString *bid, NSString *name) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return;
    if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bid;
    if (!byId[bid]) byId[bid] = name;
}

static void BXBLAddFromPaths(NSMutableDictionary *byId, NSFileManager *fm, NSString *root) {
    NSArray *first = [fm contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *name in first) {
        NSString *p = [root stringByAppendingPathComponent:name];
        NSMutableArray *apps = [NSMutableArray array];
        if ([[name pathExtension] isEqualToString:@"app"]) {
            [apps addObject:p];
        } else {
            for (NSString *n2 in [fm contentsOfDirectoryAtPath:p error:NULL]) {
                if ([[n2 pathExtension] isEqualToString:@"app"]) {
                    [apps addObject:[p stringByAppendingPathComponent:n2]];
                }
            }
        }
        for (NSString *dir in apps) {
            @try {
                NSDictionary *info = [NSDictionary
                    dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"Info.plist"]];
                if (![info isKindOfClass:[NSDictionary class]]) continue;
                NSString *disp = info[@"CFBundleDisplayName"];
                if (![disp isKindOfClass:[NSString class]] || disp.length == 0)
                    disp = info[@"CFBundleName"];
                BXBLAddApp(byId, info[@"CFBundleIdentifier"], disp);
            } @catch (NSException *e) { /* 这个 bundle 跳过 */ }
        }
    }
}

static NSDictionary *BXBLBundleDirScan(void) {
    if (sBXBLScanCache) return sBXBLScanCache;
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in @[@"/Applications", @"/var/jb/Applications",
                             @"/var/containers/Bundle/Application",
                             @"/private/var/containers/Bundle/Application",
                             @"/var/jb/Containers/Bundle/Application"]) {
        @try {
            NSUInteger before = found.count;
            BXBLAddFromPaths(found, fm, root);
            (void)before;
        } @catch (NSException *e) { /* 沙箱读不到，正常 */ }
    }
    sBXBLScanCache = found;
    return found;
}

/* 黑名单页跑在「设置」进程里，而设置默认并没有加载 LaunchServices 的私有类：
 * objc_getClass("LSApplicationWorkspace") 直接返回 nil，于是 App 列表整个是空的
 * （用户反馈：页面能打开，但一个 App 都不列）。先把框架 dlopen 进来再取类。 */
static Class BXBLClass(NSString *name) {
    Class cls = objc_getClass(name.UTF8String);
    if (cls) return cls;
    static const char *kFrameworks[] = {
        "/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
        "/System/Library/PrivateFrameworks/CoreServicesInternal.framework/CoreServicesInternal",
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/LaunchServices",
        "/System/Library/Frameworks/CoreServices.framework/CoreServices",
    };
    for (NSUInteger i = 0; i < sizeof(kFrameworks) / sizeof(kFrameworks[0]); i++) {
        if (!dlopen(kFrameworks[i], RTLD_NOW | RTLD_GLOBAL)) continue;
        cls = objc_getClass(name.UTF8String);
        if (cls) break;
    }
    return cls;
}

static void BXBLEnsureLaunchServices(void) {
    static BOOL sDone = NO;
    if (sDone) return;
    sDone = YES;
    BOOL ws = BXBLClass(@"LSApplicationWorkspace") != Nil;
    BOOL proxy = BXBLClass(@"LSApplicationProxy") != Nil;
    BXBLLog([NSString stringWithFormat:@"ls ready ws=%d proxy=%d", ws, proxy]);
}

/* 兜底：公共 LaunchServices 接口拿到全部 App 的 bundle URL，逐个读 Info.plist。
 * 注册表那条路彻底不通（类拿不到 / 返回空）时才用，正常情况一次都不走。 */
static void BXBLAddViaLSUrls(NSMutableDictionary *byId) {
    void *handle = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices",
                          RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        BXBLLog([NSString stringWithFormat:@"lsurl dlopen fail %s",
                 dlerror() ? dlerror() : "?"]);
        return;
    }
    CFArrayRef (*copyURLs)(void) =
        (CFArrayRef (*)(void))dlsym(handle, "LSCopyAllApplicationURLs");
    if (!copyURLs) {
        BXBLLog(@"lsurl symbol missing");
        return;
    }
    CFArrayRef urls = copyURLs();
    if (!urls) {
        BXBLLog(@"lsurl null");
        return;
    }
    CFIndex n = CFArrayGetCount(urls);
    for (CFIndex i = 0; i < n; i++) {
        NSURL *u = (__bridge NSURL *)CFArrayGetValueAtIndex(urls, i);
        if (![u isKindOfClass:[NSURL class]]) continue;
        @try {
            NSBundle *bundle = [NSBundle bundleWithURL:u];
            NSDictionary *info = [bundle infoDictionary];
            NSString *disp = info[@"CFBundleDisplayName"];
            if (![disp isKindOfClass:[NSString class]] || disp.length == 0)
                disp = info[@"CFBundleName"];
            BXBLAddApp(byId, [bundle bundleIdentifier], disp);
        } @catch (NSException *e) { /* 这个 bundle 跳过 */ }
    }
    CFRelease(urls);
    sBXBLCountURL = byId.count;
    BXBLLog([NSString stringWithFormat:@"lsurl count=%ld total=%lu",
             (long)n, (unsigned long)byId.count]);
}

static NSArray *BXBLInstalledApps(void) {
    BXBLEnsureLaunchServices();
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    @try {
        Class wsClass = BXBLClass(@"LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        for (id app in [ws performSelector:@selector(allApplications)]) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                BXBLAddApp(byId, bid, name);
            } @catch (NSException *e) { /* ignore */ }
        }
        if ([ws respondsToSelector:@selector(allVisibleApplications)]) {
            @try {
                for (id app in [ws performSelector:@selector(allVisibleApplications)]) {
                    @try {
                        NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                        NSString *name = nil;
                        @try { name = [app performSelector:@selector(localizedName)]; }
                        @catch (NSException *e) { /* ignore */ }
                        BXBLAddApp(byId, bid, name);
                    } @catch (NSException *e) { /* ignore */ }
                }
            } @catch (NSException *e) { /* 该系统版本没有此接口 */ }
        }
        sBXBLCountLS = byId.count;

        Class proxyClass = BXBLClass(@"LSApplicationProxy");
        if ([ws respondsToSelector:@selector(systemApplications)]) {
            @try {
                for (NSString *bid in [ws performSelector:@selector(systemApplications)]) {
                    if (![bid isKindOfClass:[NSString class]]) continue;
                    NSString *name = nil;
                    @try {
                        id proxy = [proxyClass
                            performSelector:@selector(applicationProxyForIdentifier:)
                                 withObject:bid];
                        name = [proxy performSelector:@selector(localizedName)];
                    } @catch (NSException *e) { /* ignore */ }
                    BXBLAddApp(byId, bid, name);
                }
            } @catch (NSException *e) { /* ignore */ }
        }
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
    NSUInteger afterLS = byId.count;
    if (afterLS == 0) {
        /* 注册表 / 系统接口一条都没拿到：走公共 LaunchServices 兜底。 */
        BXBLAddViaLSUrls(byId);
        afterLS = byId.count;
    }
    NSDictionary *scanned = BXBLBundleDirScan();
    for (NSString *bid in scanned) BXBLAddApp(byId, bid, scanned[bid]);
    sBXBLCountSys = afterLS > sBXBLCountLS ? afterLS - sBXBLCountLS : 0;
    sBXBLCountScan = byId.count > afterLS ? byId.count - afterLS : 0;
    BXBLLog([NSString stringWithFormat:@"apps ls=%lu sys=%lu scan=%lu total=%lu",
             (unsigned long)sBXBLCountLS, (unsigned long)sBXBLCountSys,
             (unsigned long)sBXBLCountScan, (unsigned long)byId.count]);

    NSMutableArray *out = [NSMutableArray array];
    for (NSString *bid in byId) [out addObject:@{ @"id": bid, @"name": byId[bid] }];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    return out;
}

#pragma mark - 页面

@interface BXBLListController : PSListController {
    NSMutableArray *_bxRows;
    NSArray *_bxBlack;
    NSArray *_bxWhite;
}
@end

@implementation BXBLListController

- (id)bundle {
    return [NSBundle bundleForClass:[self class]];
}

- (PSSpecifier *)group:(NSString *)label footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:label];
    if (footer) [g setProperty:footer forKey:@"footerText"];
    return g;
}

- (PSSpecifier *)rowForName:(NSString *)name bundle:(NSString *)bid {
    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:
                            [NSString stringWithFormat:@"%@  ·  %@", name, bid]
                                                     target:self
                                                        set:@selector(bxSetBlocked:forSpecifier:)
                                                        get:@selector(bxGetBlocked:)
                                                     detail:nil
                                                       cell:objc_getClass("PSSwitchCell")
                                                       edit:nil];
    [row setProperty:bid forKey:@"bxBundleId"];
    return row;
}

- (id)bxGetBlocked:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"];
    return @(BXBLBlocked(bid, (NSArray *)_bxBlack, (NSArray *)_bxWhite));
}

- (void)bxSetBlocked:(id)value forSpecifier:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"];
    if (![bid isKindOfClass:[NSString class]] || !bid.length) return;
    BOOL on = [value boolValue];
    NSMutableArray *black = [(NSArray *)_bxBlack mutableCopy];
    NSMutableArray *white = [(NSArray *)_bxWhite mutableCopy];
    if (on) {
        if (![black containsObject:bid]) [black addObject:bid];
        [white removeObject:bid];
    } else {
        if (![white containsObject:bid]) [white addObject:bid];
        [black removeObject:bid];
    }
    _bxBlack = [black copy];
    _bxWhite = [white copy];
    BXBLWriteIDs(@"UserBlocklist", _bxBlack);
    BXBLWriteIDs(@"UserWhitelist", _bxWhite);
    BXBLLog([NSString stringWithFormat:@"switch %@ -> blocked=%d black=%lu white=%lu",
             bid, on, (unsigned long)_bxBlack.count, (unsigned long)_bxWhite.count]);
}

- (void)bxRefresh:(id)sender {
    sBXBLScanCache = nil;
    _bxRows = nil;
    BXBLLog(@"manual refresh");
    @try {
        [self reloadSpecifiers];
    } @catch (NSException *e) { /* ignore */ }
}

- (void)bxToggleSystemGroup:(id)sender {
    sBXBLExpandSystem = !sBXBLExpandSystem;
    _bxRows = nil;
    @try {
        [self reloadSpecifiers];
    } @catch (NSException *e) { /* ignore */ }
}

- (NSArray *)specifiers {
    if (_bxRows) return _bxRows;

    _bxBlack = BXBLReadIDs(@"UserBlocklist");
    _bxWhite = BXBLReadIDs(@"UserWhitelist");
    NSArray *apps = BXBLInstalledApps();

    NSMutableArray *third = [NSMutableArray array];
    NSMutableArray *system = [NSMutableArray array];
    NSUInteger blockedCount = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        BOOL blocked = BXBLBlocked(bid, _bxBlack, _bxWhite);
        if (blocked) blockedCount++;
        [(BXBLIsSystemBundle(bid) ? system : third)
            addObject:[self rowForName:app[@"name"] bundle:bid]];
    }

    NSMutableArray *specs = [NSMutableArray array];

    [specs addObject:[self group:@"这个页面是干什么的"
        footer:[NSString stringWithFormat:
            @"开关打开＝把这个 App 加入黑名单，它里面本插件的全部功能（边缘返回、全局返回、原生返回、返回动画）"
            @"立刻停用；关掉恢复。不用重启 App，切回去就生效。黑名单存的是 Bundle ID，"
            @"重签名版和正版 ID 不一样，按你实际装的那一行来关。页面构建 %@。", kBXBLBuild]]];

    PSSpecifier *refresh = [PSSpecifier preferenceSpecifierNamed:@"↻ 刷新列表"
                                                         target:self
                                                            set:NULL get:NULL
                                                         detail:nil
                                                           cell:objc_getClass("PSButtonCell")
                                                           edit:nil];
    [refresh setProperty:@"bxRefresh:" forKey:@"action"];
    [specs addObject:refresh];

    if (third.count) {
        [specs addObject:[self group:[NSString stringWithFormat:@"第三方 App（默认启用）· %lu 个",
                                      (unsigned long)third.count]
            footer:@"这些是你自己装的 App（含巨魔 / TrollStore / ipa 侧载）。默认全部启用插件功能，"
                    @"要屏蔽哪个就把哪一行开关打开。"]];
        [specs addObjectsFromArray:third];
    }

    if (system.count) {
        NSUInteger shown = sBXBLExpandSystem ? system.count : MIN(kBXBLSystemPreview, system.count);
        NSString *label = [NSString stringWithFormat:@"系统 App（默认已屏蔽）· %lu 个",
                           (unsigned long)system.count];
        NSString *footer = sBXBLExpandSystem
            ? @"插件默认在所有 com.apple. 开头的系统 App 里不生效。想让某个系统 App 也能用返回，"
              @"把那一行开关关掉（关掉＝加入白名单）。"
            : [NSString stringWithFormat:@"默认全部已屏蔽，这里只列出前 %lu 个。"
              @"要逐个调整或看全部，点下面这个按钮展开；展开后再点一次可以收回。",
              (unsigned long)kBXBLSystemPreview];
        [specs addObject:[self group:label footer:footer]];
        if (!sBXBLExpandSystem) {
            PSSpecifier *more = [PSSpecifier preferenceSpecifierNamed:
                                    [NSString stringWithFormat:@"▾ 展开全部 %lu 个系统 App",
                                     (unsigned long)system.count]
                                                             target:self
                                                                set:NULL get:NULL
                                                             detail:nil
                                                               cell:objc_getClass("PSButtonCell")
                                                               edit:nil];
            [more setProperty:@"bxToggleSystemGroup:" forKey:@"action"];
            [specs addObject:more];
        }
        [specs addObjectsFromArray:[system subarrayWithRange:NSMakeRange(0, shown)]];
    }

    [specs addObject:[self group:nil
        footer:[NSString stringWithFormat:
            @"当前黑名单 %lu 个、白名单 %lu 个，按当前名单实际处于屏蔽状态的 App %lu 个，"
            @"本机共列出 %lu 个 App"
            @"（注册表 %lu、系统 %lu、LaunchServices %lu、磁盘扫描 %lu）。这一行由黑名单页面现场生成，"
            @"看到它说明页面就是新版；改完开关不用重启，1 秒内生效。",
            (unsigned long)_bxBlack.count, (unsigned long)_bxWhite.count,
            (unsigned long)blockedCount, (unsigned long)apps.count,
            (unsigned long)sBXBLCountLS, (unsigned long)sBXBLCountSys,
            (unsigned long)sBXBLCountURL, (unsigned long)sBXBLCountScan]]];

    BXBLLog([NSString stringWithFormat:@"page built third=%lu system=%lu black=%lu white=%lu expand=%d",
             (unsigned long)third.count, (unsigned long)system.count,
             (unsigned long)_bxBlack.count, (unsigned long)_bxWhite.count, sBXBLExpandSystem]);
    _bxRows = specs;
    return specs;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    /* 有些系统版本的 PSListController 内部直接读 _specifiers 实例变量，不走
     * -specifiers 取值方法；只重写取值方法就会表现为「页面标题对、内容全空」。
     * 这里主动把名单塞回去，两条路都能出内容。 */
    @try {
        NSArray *rows = [self specifiers];
        if (rows.count) {
            [self setSpecifiers:rows];
        }
        BXBLLog([NSString stringWithFormat:@"viewDidLoad rows=%lu", (unsigned long)rows.count]);
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"viewDidLoad exception %@", e.name]);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    @try {
        self.title = [NSString stringWithFormat:@"黑名单 · %@", kBXBLBuild];
    } @catch (NSException *e) { /* ignore */ }
}

@end

__attribute__((constructor)) static void BXBLInit(void) {
    @autoreleasepool {
        BXBLLog([NSString stringWithFormat:@"blacklist page in dylib build=%@ pid=%d",
                 kBXBLBuild, (int)getpid()]);
    }
}

#pragma clang diagnostic pop
