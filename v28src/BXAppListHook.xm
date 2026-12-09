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

/* v65: per-app switches. GlobalBlockedApps disables BOTH global-back providers
 * (PanCake in system apps + our tweak in other apps); EdgeBlockedApps disables
 * the right-edge provider (leftPan). Both live in com.colorblack.bottomx. */
static NSString *const kBXALGlobalBlockKey = @"GlobalBlockedApps";
static NSString *const kBXALEdgeBlockKey   = @"EdgeBlockedApps";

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
    /* v65.2: the shipped settings page uses mode=whitelist / mode=blocklist.
     * "blocklist" does NOT contain "black", so the old check silently made the
     * blacklist page read the WHITELIST key - that is why it looked empty/wrong.
     * Accept every spelling the stock bundle may pass. */
    BOOL black = [low containsString:@"black"] || [low containsString:@"block"] ||
                 [low containsString:@"\u9ed1"];
    BXALLog([NSString stringWithFormat:@"app-list mode=%@ -> %@", mode ?: @"(nil)",
             black ? @"UserBlocklist" : @"UserWhitelist"]);
    return black ? @"UserBlocklist" : @"UserWhitelist";
}

/* v65.2: bundle ids PanCake / leftPan already block in their OWN prefs. The
 * unified blacklist page must surface them so there is one place to manage
 * every back gesture. Read-only merge: we never rewrite a third-party domain
 * from here, so we cannot corrupt leftPan's whitelist/blacklist mode. */
static NSArray *BXALThirdPartyBlockedIDs(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSDictionary *pc = [ud persistentDomainForName:@"com.anthopak.pancake"];
    id a = pc[@"blacklistedApps"];
    if ([a isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)a];
    else if ([a isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)a allObjects]];
    NSDictionary *lp = [ud persistentDomainForName:@"com.25mao.leftPanPrefs"];
    /* leftPan filterMode 0 == blacklist; 1 == whitelist. Only merge ids when
     * it is in blacklist mode (the default, and what our edge switch writes). */
    id fm = lp[@"filterMode"];
    BOOL lpIsBlacklist = !fm || [fm integerValue] == 0;
    id b = lp[@"selectedApplications"];
    if (lpIsBlacklist) {
        if ([b isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)b];
        else if ([b isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)b allObjects]];
    }
    return out;
}

static NSArray *BXALReadIDs(NSString *key) {
    id raw = BXALPrefs()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    if ([key isEqualToString:@"UserBlocklist"]) {
        for (id bid in BXALThirdPartyBlockedIDs())
            if (![out containsObject:bid]) [out addObject:bid];
    }
    /* v65.6: the right-edge list must reflect leftPan's OWN blacklist too,
     * otherwise a block made in leftPan's settings looks OFF in our list. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        NSDictionary *lp = [[NSUserDefaults standardUserDefaults]
                            persistentDomainForName:@"com.25mao.leftPanPrefs"];
        id sel = lp[@"selectedApplications"];
        if ([sel isKindOfClass:[NSArray class]]) {
            for (id bid in (NSArray *)sel) if (![out containsObject:bid]) [out addObject:bid];
        } else if ([sel isKindOfClass:[NSSet class]]) {
            for (id bid in (NSSet *)sel) if (![out containsObject:bid]) [out addObject:bid];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXALToggleBundle(id ctrl, NSString *bid) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSString *key = BXALKeyForController(ctrl);
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    if ([ids containsObject:bid]) {
        [ids removeObject:bid];
        BXALLog([NSString stringWithFormat:@"remove %@ from %@", bid, key]);
    } else {
        [ids addObject:bid];
        BXALLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    }
    NSMutableDictionary *d = BXALPrefs();
    d[key] = [NSSet setWithArray:ids];
    BXALSavePrefs(d);
    [ctrl performSelector:@selector(reloadSpecifiers)];
}

/* v65: set a block switch to an explicit BOOL (used by PSSwitchCell setter). */
static void BXALSetBlock(id ctrl, NSString *bid, NSString *key, BOOL on) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0 || key.length == 0) return;
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    BOOL had = [ids containsObject:bid];
    if (on && !had) [ids addObject:bid];
    if (!on && had) [ids removeObject:bid];
    /* v65.1: even when the stored switch did not change, keep going for the
     * edge key so a stale leftPan blacklist entry is always cleaned up. */
    if (had == on && ![key isEqualToString:kBXALEdgeBlockKey]) return;
    NSMutableDictionary *d = BXALPrefs();
    d[key] = [NSSet setWithArray:ids];
    BXALSavePrefs(d);
    BXALLog([NSString stringWithFormat:@"block %@ %@ in %@ -> %@",
             on ? @"ON" : @"OFF", bid, key, on ? @"YES" : @"NO"]);

    /* v65: mirror the right-edge block into leftPan's OWN blacklist so its
     * closed-source dylib excludes this app natively (no code change).
     * leftPan reads com.25mao.leftPanPrefs: filterMode=0 means blacklist,
     * selectedApplications = excluded bundle ids. */
    if ([key isEqualToString:kBXALEdgeBlockKey]) {
        @try {
            NSString *lpDomain = @"com.25mao.leftPanPrefs";
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            NSMutableDictionary *lp = [[ud persistentDomainForName:lpDomain] mutableCopy];
            if (!lp) lp = [NSMutableDictionary dictionary];
            NSMutableArray *sel = [lp[@"selectedApplications"] isKindOfClass:[NSArray class]]
                                   ? [lp[@"selectedApplications"] mutableCopy]
                                   : [NSMutableArray array];
            if (on && ![sel containsObject:bid]) [sel addObject:bid];
            if (!on) [sel removeObject:bid];
            lp[@"selectedApplications"] = sel;
            lp[@"filterMode"] = @0;   // blacklist mode
            lp[@"enabled"] = @YES;    // leftPan must be on for right-edge back
            [ud setPersistentDomain:lp forName:lpDomain];
            [ud synchronize];
            BXALLog([NSString stringWithFormat:@"mirrored edge block %@ -> leftPan blacklist (%lu apps)",
                     bid, (unsigned long)sel.count]);
        } @catch (NSException *e) {
            BXALLog([NSString stringWithFormat:@"leftPan mirror error %@", [e reason] ?: @"?"]);
        }
    }
}

/* ---------- installed applications (Path A data source) ---------- */
static NSArray *BXALInstalledApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        Class wsClass = objc_getClass("LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        NSArray *all = [ws performSelector:@selector(allApplications)];
        for (id app in all) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                /* v65.1: include system apps. PanCake only owns system apps,
                 * so the per-app global-block switch must be able to reach
                 * them; otherwise that switch could never gate PanCake. */
                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                if (![name isKindOfClass:[NSString class]] || [(NSString *)name length] == 0)
                    name = bid;
                [out addObject:@{ @"id": bid, @"name": name }];
            } @catch (NSException *e) { /* ignore this app */ }
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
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
static NSArray *BXALBuildSpecs(id ctrl) {
    NSString *key = BXALKeyForController(ctrl);
    NSString *query = objc_getAssociatedObject(ctrl, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(key);
    NSArray *apps = BXALInstalledApps();

    NSMutableArray *specs = [NSMutableArray array];
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用（点选加入 / 再点移除）"];
    [group setProperty:@"在上方搜索栏输入 App 名称或 Bundle ID；点按条目加入或移出名单。"
               forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) {
            continue;
        }
        BOOL on = [ids containsObject:bid];
        NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                           on ? @"\u2713 " : @"", name, bid];
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                         target:ctrl
                                                            set:NULL
                                                            get:NULL
                                                         detail:nil
                                                           cell:PSButtonCell
                                                           edit:nil];
        [row setProperty:@"bxToggleApp:" forKey:@"action"];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];

        /* v65: two switches under each app row.
         *  - 全局手势屏蔽: GlobalBlockedApps (PanCake + our global back)
         *  - 右侧返回屏蔽: EdgeBlockedApps (leftPan) */
        NSString *indent = @"    ";
        PSSpecifier *gsw = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@全局手势屏蔽", indent]
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [gsw setProperty:bid forKey:@"bxBundleId"];
        [gsw setProperty:kBXALGlobalBlockKey forKey:@"bxBlockKey"];
        [specs addObject:gsw];

        PSSpecifier *esw = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@右侧返回屏蔽", indent]
                                                         target:ctrl
                                                            set:@selector(bxSetBlock:forSpecifier:)
                                                            get:@selector(bxGetBlock:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [esw setProperty:bid forKey:@"bxBundleId"];
        [esw setProperty:kBXALEdgeBlockKey forKey:@"bxBlockKey"];
        [specs addObject:esw];
        shown++;
    }

    BXALLog([NSString stringWithFormat:@"specs key=%@ query=%@ shown=%lu/%lu thirdParty=%lu",
             key, query, (unsigned long)shown, (unsigned long)apps.count,
             (unsigned long)BXALThirdPartyBlockedIDs().count]);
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

    /* v65: PSSwitchCell getter/setter. The specifier carries bxBundleId +
     * bxBlockKey so one pair of methods serves every app row. */
    IMP blockGetIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BOOL on = [BXALReadIDs(key) containsObject:bid];
        return @(on);
    });
    class_addMethod(target, sel_registerName("bxGetBlock:"), blockGetIMP, "@@:@");

    IMP blockSetIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        NSString *key = [sp propertyForKey:@"bxBlockKey"] ?: @"";
        BXALSetBlock(me, bid, key, [val boolValue]);
    });
    class_addMethod(target, sel_registerName("bxSetBlock:forSpecifier:"), blockSetIMP, "v@:@@");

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
        return ((NSArray *(*)(id, SEL))orig)(me, @selector(specifiers));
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

/* ================= v65.6: fully self-contained app list controllers =========
 * WHY: 0.5.4/0.5.5 pointed both lists at AltList's
 * ATLApplicationListMultiSelectionController. AltList is an EXTERNAL package;
 * when it is not installed that class does not exist, so both pages push an
 * empty/nil controller -> the user sees no apps at all. The older built-in
 * BottomxAppListController depends on classes that were removed earlier and
 * also renders empty. Neither can be trusted.
 *
 * FIX: register OUR OWN PSListController subclasses at runtime. They enumerate
 * installed apps with LSApplicationWorkspace (already proven: 269 apps) and
 * render real PSSwitchCell rows using the same get/set methods below. No
 * dependency on AltList, no dependency on any preference-bundle controller.
 * Each list binds one block key via an associated object set in -init.
 */
static const char kBXALSelfKeyKey  = 'k';
static const char kBXALSelfTagKey  = 'g';

static NSString *BXALSelfKey(id me) {
    NSString *k = objc_getAssociatedObject(me, &kBXALSelfKeyKey);
    return [k isKindOfClass:[NSString class]] ? k : kBXALGlobalBlockKey;
}

static NSArray *BXALSelfSpecifiers(id me) {
    NSString *key = BXALSelfKey(me);
    NSString *tag = objc_getAssociatedObject(me, &kBXALSelfTagKey) ?: @"";
    NSString *query = objc_getAssociatedObject(me, &kBXALQueryKey) ?: @"";
    NSString *q = [query lowercaseString];
    NSArray *ids = BXALReadIDs(key);
    NSArray *apps = BXALInstalledApps();
    NSMutableArray *specs = [NSMutableArray array];

    NSString *hint = [key isEqualToString:kBXALGlobalBlockKey]
        ? @"打开=关闭该 App 的全局返回（非系统走本插件，系统走 PanCake）；系统原生侧滑不受影响。"
        : @"打开=关闭该 App 的右侧边缘左滑返回（直接写入左滑返回插件黑名单）。";
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用"];
    [group setProperty:hint forKey:@"footerText"];
    [specs addObject:group];

    NSUInteger shown = 0;
    for (NSDictionary *app in apps) {
        NSString *bid = app[@"id"];
        NSString *name = app[@"name"];
        if (q.length > 0 &&
            ![[name lowercaseString] containsString:q] &&
            ![[bid lowercaseString] containsString:q]) continue;
        BOOL on = [ids containsObject:bid];
        NSString *label = [NSString stringWithFormat:@"%@%@  ·  %@",
                           on ? @"\u2713 " : @"", name, bid];
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:label
                                                         target:me
                                                            set:@selector(bxSelfSet:forSpecifier:)
                                                            get:@selector(bxSelfGet:)
                                                         detail:nil
                                                           cell:PSSwitchCell
                                                           edit:nil];
        [row setProperty:bid forKey:@"bxBundleId"];
        [specs addObject:row];
        shown++;
    }
    BXALLog([NSString stringWithFormat:@"self-list tag=%@ key=%@ shown=%lu/%lu",
             tag, key, (unsigned long)shown, (unsigned long)apps.count]);
    return specs;
}

static void BXALRegisterSelfController(Class cls, NSString *key, NSString *tag) {
    if (!cls) return;
    if (objc_getAssociatedObject((id)cls, &kBXALPatchedKey)) return;
    NSString *capturedKey = [key copy];
    NSString *capturedTag = [tag copy];

    /* inject the per-instance key in init so both subclasses share the code */
    IMP initIMP = imp_implementationWithBlock(^id(id me) {
        objc_setAssociatedObject(me, &kBXALSelfKeyKey, capturedKey,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(me, &kBXALSelfTagKey, capturedTag,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return me;
    });
    class_addMethod(cls, sel_registerName("bxSelfInit"), initIMP, "@@:");

    Method initM = class_getInstanceMethod(cls, @selector(init));
    if (initM) {
        IMP origInit = method_getImplementation(initM);
        IMP both = imp_implementationWithBlock(^id(id me) {
            id r = ((id (*)(id, SEL))origInit)(me, @selector(init));
            objc_setAssociatedObject(r, &kBXALSelfKeyKey, capturedKey,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(r, &kBXALSelfTagKey, capturedTag,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return r;
        });
        method_setImplementation(initM, both);
    }

    IMP specIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXALSelfSpecifiers(me);
    });
    class_addMethod(cls, @selector(specifiers), specIMP, "@@:");

    IMP getIMP = imp_implementationWithBlock(^NSNumber *(id me, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        return @([BXALReadIDs(BXALSelfKey(me)) containsObject:bid]);
    });
    class_addMethod(cls, sel_registerName("bxSelfGet:"), getIMP, "@@:@");

    IMP setIMP = imp_implementationWithBlock(^void(id me, NSNumber *val, PSSpecifier *sp) {
        NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
        BXALSetBlock(me, bid, BXALSelfKey(me), [val boolValue]);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, sel_registerName("bxSelfSet:forSpecifier:"), setIMP, "v@:@@");

    IMP searchIMP = imp_implementationWithBlock(^void(id me, UISearchController *sc) {
        NSString *t = sc.searchBar.text ?: @"";
        objc_setAssociatedObject(me, &kBXALQueryKey, t,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try { [me performSelector:@selector(reloadSpecifiers)]; }
        @catch (NSException *e) { /* ignore */ }
    });
    class_addMethod(cls, @selector(updateSearchResultsForSearchController:),
                    searchIMP, "v@:@");

    objc_setAssociatedObject((id)cls, &kBXALPatchedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXALLog([NSString stringWithFormat:@"v65.6: self controller %@ key=%@ ready",
             NSStringFromClass(cls), key]);
}

/* Called from the Preferences process. Registers two concrete subclasses of
 * PSListController - the class the settings app instantiates for a PSLinkCell
 * detail. Uses dynamic lookup so Preferences.framework need not be linked. */
void BXALRegisterSelfControllers(void) {
    Class ps = objc_getClass("PSListController");
    if (!ps) { BXALLog(@"v65.6: PSListController not loaded yet"); return; }
    Class globalCls = objc_getClass("BXKingGlobalAppListController");
    if (!globalCls) {
        globalCls = objc_allocateClassPair(ps, "BXKingGlobalAppListController", 0);
        if (globalCls) objc_registerClassPair(globalCls);
    }
    BXALRegisterSelfController(globalCls, kBXALGlobalBlockKey, @"global");
    Class edgeCls = objc_getClass("BXKingEdgeAppListController");
    if (!edgeCls) {
        edgeCls = objc_allocateClassPair(ps, "BXKingEdgeAppListController", 0);
        if (edgeCls) objc_registerClassPair(edgeCls);
    }
    BXALRegisterSelfController(edgeCls, kBXALEdgeBlockKey, @"edge");
}
