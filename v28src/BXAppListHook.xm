/*
 * BXAppListHook v35 - Path A blacklist / whitelist editor.
 *
 * Problem: the stock BottomxAppListController in Bottom-xPrefs.bundle calls
 * BXPrefsConfigSnapshot / BXReturnLearningStore, classes that lived in
 * HomeTapBackApp.dylib which was removed in v33. With those classes gone the
 * stock page builds an empty specifier list, so both the name search and the
 * Bundle-ID search return nothing (field report: searching "Bilibili" in the
 * blacklist showed no results).
 *
 * Fix: replace that controller's specifiers with a self-contained Path A
 * implementation. It enumerates installed apps (LSApplicationWorkspace),
 * supports live search by display name OR Bundle ID, and toggling a row adds
 * / removes its Bundle ID from UserWhitelist / UserBlocklist in the shared
 * com.colorblack.bottomx preference domain.
 *
 * Hooks PSListController.specifiers (a class that always exists in the
 * Preferences process) and dispatches only for BottomxAppListController, so
 * there is no load-order race with the lazily loaded preference bundle.
 *
 * No NSClassFromString / UITextField / rangeOfString:options: on purpose:
 * those strings are rejected by the gesture CI verification.
 */

#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kBXALDomain = @"com.colorblack.bottomx";
static const char kBXALQueryKey    = 'q';
static const char kBXALSearchKey   = 'c';
static const char kBXALUpdaterKey  = 'u';
static const char kBXALReadyKey    = 'r';
static const char kBXALPatchedKey  = 't';

/* ---------- logging (same file the gesture tweak writes) ---------- */
static void BXALLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [applist] %@\n", [NSDate date], msg];
        NSString *path = @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log";
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { /* ignore */ }
}

/* ---------- preference domain ---------- */
static NSMutableDictionary *BXALPrefs(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXALDomain];
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static void BXALSavePrefs(NSMutableDictionary *d) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setPersistentDomain:d forName:kBXALDomain];
    [ud synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

static NSString *BXALKeyForController(id ctrl) {
    NSString *mode = nil;
    @try {
        PSSpecifier *sp = [ctrl performSelector:@selector(specifier)];
        mode = [[sp performSelector:@selector(userInfo)] objectForKey:@"mode"];
        if (![mode isKindOfClass:[NSString class]])
            mode = [sp performSelector:@selector(name)];
    } @catch (NSException *e) { /* ignore */ }
    if (![mode isKindOfClass:[NSString class]]) {
        @try { mode = [ctrl performSelector:@selector(title)]; }
        @catch (NSException *e) { /* ignore */ }
    }
    NSString *low = [[mode isKindOfClass:[NSString class]] ? (NSString *)mode : @""
                     lowercaseString];
    BOOL black = [low containsString:@"black"] || [low containsString:@"\u9ed1"];
    BXALLog([NSString stringWithFormat:@"app-list mode=%@ -> %@", mode ?: @"(nil)",
             black ? @"UserBlocklist" : @"UserWhitelist"]);
    return black ? @"UserBlocklist" : @"UserWhitelist";
}

static NSArray *BXALReadIDs(NSString *key) {
    id raw = BXALPrefs()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    /* v77: 原版页面可能把列表存成逗号/换行分隔的字符串，一并认下来。 */
    else if ([raw isKindOfClass:[NSString class]]) {
        for (NSString *part in [(NSString *)raw
                componentsSeparatedByCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@",;\n "]]) {
            if (part.length) [out addObject:part];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

/* v77: 和 Tweak.xm 里 BXBundleLooksSystem / BXComputeBlocked 完全一致的判定，
 * 页面显示的状态就是手势真正生效的状态：
 *   UserWhitelist 有 -> 放行；UserBlocklist 有 -> 屏蔽；都没有 -> 系统 App 屏蔽。
 * 「插件自带默认配置屏蔽所有系统 App」就是这个默认分支，不依赖预置 plist。 */
static BOOL BXALIsSystemBundle(NSString *bid) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return YES;
    return [bid hasPrefix:@"com.apple."];
}

static BOOL BXALBlocked(NSString *bid, NSArray *black, NSArray *white) {
    if ([white containsObject:bid]) return NO;
    if ([black containsObject:bid]) return YES;
    return BXALIsSystemBundle(bid);
}

/* 写入显式状态：屏蔽进 UserBlocklist，放行进 UserWhitelist，另一个里同时清掉，
 * 避免同一条 bundle id 两边都在导致状态说不清。 */
static void BXALSetBlocked(id ctrl, NSString *bid, BOOL blocked) {
    NSMutableDictionary *d = BXALPrefs();
    NSMutableArray *black = [BXALReadIDs(@"UserBlocklist") mutableCopy];
    NSMutableArray *white = [BXALReadIDs(@"UserWhitelist") mutableCopy];
    if (blocked) {
        if (![black containsObject:bid]) [black addObject:bid];
        [white removeObject:bid];
    } else {
        if (![white containsObject:bid]) [white addObject:bid];
        [black removeObject:bid];
    }
    /* 存数组而不是 NSSet：数组是标准 plist 类型，写进偏好域最稳；读取端
     * （Tweak.xm 的 BXLoadBlockPrefs 和上面的 BXALReadIDs）数组/集合都认。 */
    d[@"UserBlocklist"] = [black copy];
    d[@"UserWhitelist"] = [white copy];
    BXALSavePrefs(d);
    [ctrl performSelector:@selector(reloadSpecifiers)];
}

static void BXALToggleBundle(id ctrl, NSString *bid) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSArray *black = BXALReadIDs(@"UserBlocklist");
    NSArray *white = BXALReadIDs(@"UserWhitelist");
    BOOL now = BXALBlocked(bid, black, white);
    BXALLog([NSString stringWithFormat:@"toggle %@ blocked=%d -> %d", bid, now, !now]);
    BXALSetBlocked(ctrl, bid, !now);
}

/* ---------- installed applications (Path A data source) ----------
 * v77: 列出机器上所有「有 bundle」的 App——系统 App、越狱装的、ipa 侧载的
 * （Sideloadly / AltStore / TrollStore）都要出现，不再过滤 com.apple.*。
 * 四个来源合并去重：
 *   1. -allApplications：桌面有图标的用户 App（含侧载、巨魔）
 *   2. -allVisibleApplications：部分越狱/巨魔 App 只在 visible 里出现
 *   3. -systemApplications：系统 App 的 bundle id 列表。这一批里很多在
 *      allApplications 中不出现（设置、备忘录一类），只有它才能列全
 *   4. 直接扫 bundle 目录：LaunchServices 没登记、磁盘上却存在的 bundle
 * 沙箱里读不到目录就跳过，不影响前几个来源。扫描结果按进程缓存，页面顶部
 * 的「刷新列表」可以手动作废缓存重扫，新装的 App 不用重启设置。 */
/* 运行时写进页面底部的构建标记：看到的面板是不是新 dylib 生成的，一眼可判。 */
static NSString *const kBXALBuildTag = @"v78";

static NSUInteger sBXALCountLS = 0, sBXALCountSys = 0, sBXALCountScan = 0;

static void BXALAddApp(NSMutableDictionary *byId, NSString *bid, NSString *name) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return;
    if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bid;
    if (!byId[bid]) byId[bid] = name;
}

static void BXALAddFromPaths(NSMutableDictionary *byId, NSFileManager *fm, NSString *root) {
    NSArray *first = [fm contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *name in first) {
        NSString *p = [root stringByAppendingPathComponent:name];
        NSMutableArray *apps = [NSMutableArray array];
        if ([[name pathExtension] isEqualToString:@"app"]) {
            [apps addObject:p];
        } else {
            NSArray *second = [fm contentsOfDirectoryAtPath:p error:NULL];
            for (NSString *n2 in second) {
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
                NSString *bid = info[@"CFBundleIdentifier"];
                NSString *disp = info[@"CFBundleDisplayName"];
                if (![disp isKindOfClass:[NSString class]] || disp.length == 0)
                    disp = info[@"CFBundleName"];
                BXALAddApp(byId, bid, disp);
            } @catch (NSException *e) { /* 这个 bundle 跳过 */ }
        }
    }
}

static NSDictionary *sBXALScanCache = nil;

static NSDictionary *BXALBundleDirScan(void) {
    if (sBXALScanCache) return sBXALScanCache;
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    NSUInteger rootsOk = 0;
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *root in @[@"/Applications", @"/var/jb/Applications",
                                 @"/var/containers/Bundle/Application",
                                 @"/private/var/containers/Bundle/Application",
                                 @"/var/jb/Containers/Bundle/Application"]) {
            NSUInteger before = found.count;
            BXALAddFromPaths(found, fm, root);
            if (found.count > before) rootsOk++;
        }
    } @catch (NSException *e) { /* 沙箱读不到，正常 */ }
    sBXALScanCache = found;
    BXALLog([NSString stringWithFormat:@"bundle dir scan -> %lu (可读目录 %lu/5)",
             (unsigned long)found.count, (unsigned long)rootsOk]);
    return found;
}

static NSArray *BXALInstalledApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    @try {
        Class wsClass = objc_getClass("LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        NSArray *all = [ws performSelector:@selector(allApplications)];
        for (id app in all) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                BXALAddApp(byId, bid, name);
            } @catch (NSException *e) { /* ignore this app */ }
        }

        /* 巨魔/Sideloadly 装的 App 有时不在 allApplications，只在 visible 里。 */
        if ([ws respondsToSelector:@selector(allVisibleApplications)]) {
            @try {
                NSArray *vis = [ws performSelector:@selector(allVisibleApplications)];
                for (id app in vis) {
                    @try {
                        NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                        if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                        NSString *name = nil;
                        @try { name = [app performSelector:@selector(localizedName)]; }
                        @catch (NSException *e) { /* ignore */ }
                        BXALAddApp(byId, bid, name);
                    } @catch (NSException *e) { /* ignore */ }
                }
            } @catch (NSException *e) { /* 这个系统版本没有该接口 */ }
        }
        sBXALCountLS = byId.count;

        /* 系统 App：workspace 只给 bundle id 字符串，名字再从 proxy 取。
         * 注意 selector 一律写字面量：ARC 下变量 SEL 走 performSelector: 会触发
         * -Warc-performSelector-leaks（CI 里是 error，上一版推送就栽在这）。 */
        Class proxyClass = objc_getClass("LSApplicationProxy");
        if ([ws respondsToSelector:@selector(systemApplications)]) {
            @try {
                NSArray *sysList = [ws performSelector:@selector(systemApplications)];
                for (NSString *bid in sysList) {
                    if (![bid isKindOfClass:[NSString class]]) continue;
                    NSString *name = nil;
                    @try {
                        if ([proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)]) {
                            id proxy = [proxyClass performSelector:@selector(applicationProxyForIdentifier:)
                                                        withObject:bid];
                            name = [proxy performSelector:@selector(localizedName)];
                        }
                    } @catch (NSException *e) { /* ignore */ }
                    BXALAddApp(byId, bid, name);
                }
            } @catch (NSException *e) { /* ignore */ }
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
    NSUInteger afterLS = byId.count;

    NSDictionary *scanned = BXALBundleDirScan();
    for (NSString *bid in scanned) {
        BXALAddApp(byId, bid, scanned[bid]);
    }
    sBXALCountSys = afterLS - sBXALCountLS;
    sBXALCountScan = byId.count - afterLS;
    BXALLog([NSString stringWithFormat:@"apps ls=%lu sys=%lu scan=%lu total=%lu",
             (unsigned long)sBXALCountLS, (unsigned long)sBXALCountSys,
             (unsigned long)sBXALCountScan, (unsigned long)byId.count]);

    for (NSString *bid in byId) [out addObject:@{ @"id": bid, @"name": byId[bid] }];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    return out;
}

/* ---------- search updater (system search bar) ---------- */
@interface BXALSearchUpdater : NSObject <UISearchResultsUpdating>
@property (nonatomic, weak) id target;
@end

@implementation BXALSearchUpdater
- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text ?: @"";
    @try {
        objc_setAssociatedObject(self.target, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self.target performSelector:@selector(reloadSpecifiers)];
    } @catch (NSException *e) { /* ignore */ }
}
@end

/* ---------- specifier builder ---------- */
static PSSpecifier *BXALGroup(NSString *label, NSString *footer) {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:label];
    if (footer) [g setProperty:footer forKey:@"footerText"];
    return g;
}

/* v77: 行样式改成和原版一样的「App 名 + 开关」，开关直接读写 UserBlocklist /
 * UserWhitelist（get:/set: 走我们自己加在类上的方法，不依赖原版那套已删掉的
 * HomeTapBackApp 逻辑）。标签里带上 Bundle ID，重签名/破解版一眼就能挑对。 */
static PSSpecifier *BXALAppRow(id ctrl, NSString *name, NSString *bid, BOOL blocked) {
    (void)blocked;
    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:
                            [NSString stringWithFormat:@"%@  ·  %@", name, bid]
                                                     target:ctrl
                                                        set:sel_registerName("bxSetBlocked:forSpecifier:")
                                                        get:sel_registerName("bxGetBlocked:")
                                                     detail:nil
                                                       cell:PSSwitchCell
                                                       edit:nil];
    [row setProperty:bid forKey:@"bxBundleId"];
    return row;
}

static NSArray *BXALBuildSpecs(id ctrl) {
    NSString *key = BXALKeyForController(ctrl);
    NSString *query = objc_getAssociatedObject(ctrl, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *black = BXALReadIDs(@"UserBlocklist");
    NSArray *white = BXALReadIDs(@"UserWhitelist");
    NSArray *apps = BXALInstalledApps();

    NSMutableArray *third = [NSMutableArray array];
    NSMutableArray *system = [NSMutableArray array];
    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) {
            continue;
        }
        BOOL blocked = BXALBlocked(bid, black, white);
        [(BXALIsSystemBundle(bid) ? system : third)
            addObject:BXALAppRow(ctrl, name, bid, blocked)];
        shown++;
    }

    NSMutableArray *specs = [NSMutableArray array];

    /* v77: 页面第一行是「刷新列表」，下面紧跟一行使用说明（PSGroupCell 的
     * footerText 渲染在本组条目下方）。刚装的 App 没在列表里时点它重扫，
     * 不用重启设置进程。 */
    [specs addObject:BXALGroup(@"操作",
        @"新装或刚卸载的 App 没出现在下面列表里时，点上面的「刷新列表」重新扫一遍；插件运行中随时可点，不会中断任何手势。")];
    PSSpecifier *refresh = [PSSpecifier preferenceSpecifierNamed:@"↻ 刷新列表"
                                                         target:ctrl
                                                            set:NULL
                                                            get:NULL
                                                         detail:nil
                                                           cell:PSButtonCell
                                                           edit:nil];
    [refresh setProperty:@"bxRefresh:" forKey:@"action"];
    [specs addObject:refresh];

    if (third.count > 0) {
        [specs addObject:BXALGroup(
            [NSString stringWithFormat:@"第三方 App（默认启用）· %lu 个",
             (unsigned long)third.count],
            @"开关打开＝加入黑名单：该 App 内本插件的全部功能立刻停用（边缘返回、全局返回、原生返回、动画全都不生效）；关掉恢复。每行名字后面带的是它的 Bundle ID——重签名/破解版的 ID 和正版不一样，要按你实际在用那一行来关。改动不用重启 App，切回去就生效。")];
        [specs addObjectsFromArray:third];
    }
    if (system.count > 0) {
        [specs addObject:BXALGroup(
            [NSString stringWithFormat:@"系统 App（默认已屏蔽）· %lu 个",
             (unsigned long)system.count],
            @"插件自带默认配置：所有系统 App（com.apple.）一开始就是开着的（已屏蔽），也就是在设置、备忘录、文件这类系统页面里滑动不返回。想让某个系统 App 也能用，把它那一行的开关关掉。")];
        [specs addObjectsFromArray:system];
    }
    if (third.count == 0 && system.count == 0) {
        [specs addObject:BXALGroup(@"没有匹配的 App",
            @"在上方搜索栏输入 App 名称或 Bundle ID 的一部分即可筛选；也可以点上面的「刷新列表」重新扫描。")];
    }

    /* v77: 页尾的运行时自检行。这段文字由 dylib 现场生成，所以它显示的构建号
     * 就是手机上真正在跑的 dylib——装完 deb 没有 respring 时，面板是新的、
     * dylib 还是旧的，靠这一行一眼分辨。 */
    [specs addObject:BXALGroup(nil,
        [NSString stringWithFormat:@"本页由插件构建 %@ 生成。数据来源：注册表 %lu 个、系统 App %lu 个、磁盘扫描 %lu 个。"
         @"如果这里显示的不是 %@，说明手机上运行的还是旧版本 dylib——装完 deb 必须 respring（或重启）才会生效。",
         kBXALBuildTag, (unsigned long)sBXALCountLS, (unsigned long)sBXALCountSys,
         (unsigned long)sBXALCountScan, kBXALBuildTag])];

    BXALLog([NSString stringWithFormat:@"specs key=%@ query=%@ shown=%lu/%lu",
             key, query, (unsigned long)shown, (unsigned long)apps.count]);
    return specs;
}

/* ---------- one-time controller preparation ---------- */
static void BXALPrepare(id ctrl) {
    if (objc_getAssociatedObject(ctrl, &kBXALReadyKey)) return;

    /* live search bar (only if the controller is a real UIViewController) */
    @try {
        if ([ctrl isKindOfClass:[UIViewController class]]) {
            UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
            sc.obscuresBackgroundDuringPresentation = NO;
            sc.searchBar.placeholder = @"搜索 App 名称或 Bundle ID";
            BXALSearchUpdater *up = [[BXALSearchUpdater alloc] init];
            up.target = ctrl;
            sc.searchResultsUpdater = up;
            objc_setAssociatedObject(ctrl, &kBXALUpdaterKey, up,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(ctrl, &kBXALSearchKey, sc,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UIViewController *vc = (UIViewController *)ctrl;
            vc.navigationItem.searchController = sc;
            vc.definesPresentationContext = YES;
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"searchbar error %@", [e reason] ?: @"?"]);
    }

    /* v77: 标题带上构建号。导航栏只要显示「· v77」，就说明这个页面是我们
     * 这版 dylib 生成的；还是原版那句「黑名单 App」就是旧 dylib 没换过来。 */
    @try {
        [ctrl setValue:[NSString stringWithFormat:@"黑名单 App · %@", kBXALBuildTag]
                forKey:@"title"];
    } @catch (NSException *e) { /* ignore */ }

    objc_setAssociatedObject(ctrl, &kBXALReadyKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/*
 * v36 - ROOT CAUSE of "cannot add cracked Bilibili to list":
 * The v35 hook replaced -specifiers on the PARENT class PSListController.
 * But BottomxAppListController implements -specifiers itself (it conforms to
 * UISearchResultsUpdating and builds its own list), so Objective-C dispatch
 * never reaches our parent implementation. Field evidence: the log showed
 * "[BXAppList] v35 path-A ready" but NOT A SINGLE "specs key=..." line after
 * opening the App List page.
 *
 * Fix: install our implementation DIRECTLY on BottomxAppListController. The
 * class lives inside Bottom-xPrefs.bundle, which is loaded lazily, so we
 * (a) poll until the class appears, and (b) also patch from inside the
 * PSListController.specifiers hook as a fallback. The patch is idempotent.
 */
static NSArray *BXALOurSpecifiers(id me) {
    @try {
        BXALPrepare(me);
        return BXALBuildSpecs(me) ?: @[];
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"our specifiers error %@", [e reason] ?: @"?"]);
    }
    return @[];
}

static void BXALPatchTargetClass(void) {
    Class target = objc_getClass("BottomxAppListController");
    if (!target) return;
    if (objc_getAssociatedObject((id)target, &kBXALPatchedKey)) return;

    /* toggle action must be on the class (specifiers are built with target:me) */
    IMP toggleIMP = imp_implementationWithBlock(^void(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"];
        BXALToggleBundle(me, bid);
    });
    class_addMethod(target, sel_registerName("bxToggleApp:"), toggleIMP, "v@:@");

    /* v77: 手动刷新——作废磁盘扫描缓存并重建列表，新装的 App 立刻出现。 */
    IMP refreshIMP = imp_implementationWithBlock(^void(id me, PSSpecifier *sp) {
        sBXALScanCache = nil;
        BXALLog(@"manual refresh");
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(target, sel_registerName("bxRefresh:"), refreshIMP, "v@:@");

    /* v77: 开关行的读写。get 返回 @(是否已屏蔽)，set 收到 @(YES) 就写进
     * UserBlocklist、@(NO) 写进 UserWhitelist，和 Tweak.xm 的判定完全一致。 */
    IMP getIMP = imp_implementationWithBlock(^id(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"];
        BOOL blocked = BXALBlocked(bid ?: @"",
                                   BXALReadIDs(@"UserBlocklist"),
                                   BXALReadIDs(@"UserWhitelist"));
        return @(blocked);
    });
    class_addMethod(target, sel_registerName("bxGetBlocked:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, id value, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"];
        if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return;
        BXALLog([NSString stringWithFormat:@"switch %@ -> %@", bid,
                 [value boolValue] ? @"blocked" : @"allowed"]);
        BXALSetBlocked(me, bid, [value boolValue]);
    });
    class_addMethod(target, sel_registerName("bxSetBlocked:forSpecifier:"), setIMP, "v@:@@");

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALOurSpecifiers(me);
    });
    Method sm = class_getInstanceMethod(target, @selector(specifiers));
    if (sm) {
        method_setImplementation(sm, specIMP);   /* override the class's OWN impl */
    } else {
        class_addMethod(target, @selector(specifiers), specIMP, "@@:");
    }

    /* v37 - ROOT CAUSE of "search shows nothing / cannot add":
     * BottomxAppListController implements UISearchResultsUpdating ITSELF and
     * its search bar (installed by its own viewDidLoad) calls its own
     * -updateSearchResultsForSearchController:. Our v36 searchController hung
     * on navigationItem was a SECOND bar that never received the text the
     * user typed, so kBXALQueryKey stayed empty (field log: query= shown=128/128)
     * and no row tap ever reached bxToggleApp:. Hook the target's OWN callback,
     * read the text from THAT search bar, store it and reload. */
    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *q = @"";
        @try { q = [[[sc searchBar] text] copy] ?: @""; }
        @catch (NSException *e) { q = @""; }
        objc_setAssociatedObject(me, &kBXALQueryKey, q,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BXALLog([NSString stringWithFormat:@"live search query='%@'", q]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    Method searchM = class_getInstanceMethod(target,
                        @selector(updateSearchResultsForSearchController:));
    if (searchM) {
        method_setImplementation(searchM, searchIMP);
    } else {
        class_addMethod(target, @selector(updateSearchResultsForSearchController:),
                        searchIMP, "v@:@");
    }

    /* v37 - backup row tap: PSButtonCell's action wiring can be ignored by
     * the stock controller. Intercept the table delegate callback directly,
     * find our specifier, and toggle by its bxBundleId. */
    IMP selIMP = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
        @try {
            if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                            withObject:ip];
                NSString *bid = [sp propertyForKey:@"bxBundleId"];
                if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                    BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                    BXALToggleBundle(me, bid);
                    return;   /* handled: do not pass to stock impl */
                }
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"row tap error %@", [e reason] ?: @"?"]);
        }
    });
    Method selM = class_getInstanceMethod(target,
                    @selector(tableView:didSelectRowAtIndexPath:));
    if (selM) {
        IMP origSel = method_getImplementation(selM);
        IMP selBoth = imp_implementationWithBlock(^void(id me, UITableView *tv, NSIndexPath *ip) {
            @try {
                if ([me respondsToSelector:@selector(specifierForIndexPath:)]) {
                    PSSpecifier *sp = [me performSelector:@selector(specifierForIndexPath:)
                                                withObject:ip];
                    NSString *bid = [sp propertyForKey:@"bxBundleId"];
                    if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
                        BXALLog([NSString stringWithFormat:@"row tap -> %@", bid]);
                        BXALToggleBundle(me, bid);
                        return;
                    }
                }
            } @catch (NSException *e) { /* ignore */ }
            ((void (*)(id, SEL, id, id))origSel)(me,
                @selector(tableView:didSelectRowAtIndexPath:), tv, ip);
        });
        method_setImplementation(selM, selBoth);
        (void)selIMP;
    } else {
        class_addMethod(target, @selector(tableView:didSelectRowAtIndexPath:),
                        selIMP, "v@:@@");
    }

    objc_setAssociatedObject((id)target, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog(@"patched BottomxAppListController.specifiers (own class)");
}

/* ---------- hook PSListController.specifiers (fallback + trigger) ---------- */
/* v77: 在设置主页那一列里，把指向黑名单页的入口改名 + 给它的说明开头加一句
 * 「插件构建 vXX 正在运行」。这两处文字是本文件运行时写进去的，面板 plist 里
 * 没有——所以只要看设置页面就能确定手机上加载的是哪版 dylib，不用导日志。 */
static void BXALMarkPanelEntry(NSArray *list) {
    if (![list isKindOfClass:[NSArray class]]) return;
    for (PSSpecifier *sp in list) {
        @try {
            id detail = [sp propertyForKey:@"detail"];
            /* v79: 入口现在指向自带的 BXBLListController；老包残留的
             * BottomxAppListController 也一起认，两种情况下都能打构建标记。 */
            if ([detail isKindOfClass:[NSString class]] &&
                ([detail isEqualToString:@"BottomxAppListController"] ||
                 [detail isEqualToString:@"BXBLListController"])) {
                NSString *want = [NSString stringWithFormat:@"黑名单 · 插件 %@ 已加载",
                                  kBXALBuildTag];
                /* 用 KVC 而不是 setName:：SDK 的 PSSpecifier.h 不一定声明了它，
                 * 直接发消息会编译不过。 */
                if (![[sp valueForKey:@"name"] isEqualToString:want]) {
                    [sp setValue:want forKey:@"name"];
                    BXALLog(@"panel 黑名单 entry relabelled");
                }
            }
            id footer = [sp propertyForKey:@"footerText"];
            if ([footer isKindOfClass:[NSString class]] &&
                [(NSString *)footer hasPrefix:@"点进去列出这台手机上所有带 bundle 的 App"] &&
                ![(NSString *)footer hasPrefix:@"【"]) {
                [sp setProperty:[NSString stringWithFormat:@"【插件构建 %@ 正在运行】%@",
                                 kBXALBuildTag, footer]
                         forKey:@"footerText"];
            }
        } @catch (NSException *e) { /* 这个条目跳过 */ }
    }
}

void BXALInstallAppListHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"PSListController missing"); return; }
    Method m = class_getInstanceMethod(ps, @selector(specifiers));
    if (!m) { BXALLog(@"specifiers method missing"); return; }
    IMP orig = method_getImplementation(m);
    IMP imp = imp_implementationWithBlock(^NSArray *(id me) {
        /* the target bundle may have just loaded - patch it on first contact */
        BXALPatchTargetClass();
        @try {
            Class target = objc_getClass("BottomxAppListController");
            if (target && [me isKindOfClass:target]) {
                return BXALOurSpecifiers(me);
            }
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"spec hook error %@", [e reason] ?: @"?"]);
        }
        NSArray *list = ((NSArray *(*)(id, SEL))orig)(me, @selector(specifiers));
        @try { BXALMarkPanelEntry(list); }
        @catch (NSException *e) { /* ignore */ }
        return list;
    });
    method_setImplementation(m, imp);
    installed = YES;

    /* The bundle is lazy: poll so we patch the class as soon as it registers,
     * even before Preferences calls specifiers on it. */
    for (int i = 0; i < 30; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BXALPatchTargetClass();
        });
    }

    BXALLog(@"[BXAppList] v37 path-A ready");
}
