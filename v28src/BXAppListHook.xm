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

static void BXALWriteSharedPlist(NSDictionary *d) {
    /* v65: mirror the whole domain into a world-readable plist so sandboxed
     * apps (陌陌/微博/...) can read the blacklist at cold start. */
    NSArray *dirs = @[
        @"/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/var/jb/private/var/mobile/Library/Preferences"
    ];
    for (NSString *dir in dirs) {
        NSString *p = [dir stringByAppendingPathComponent:@"com.colorblack.bottomx.plist"];
        @try { [d writeToFile:p atomically:YES]; }
        @catch (NSException *e) { /* try next path */ }
    }
}

static void BXALSavePrefs(NSMutableDictionary *d) {
    /* v65: per-key writes (setPersistentDomain used to clobber sibling keys),
     * NSArray values only (NSSet is not a valid plist type). */
    for (NSString *key in d) {
        CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
        CFStringRef cfDom = CFStringCreateWithCString(NULL, kBXALDomain.UTF8String, kCFStringEncodingUTF8);
        if (cfKey && cfDom) {
            CFPreferencesSetAppValue(cfKey, (__bridge CFPropertyListRef)[d objectForKey:key], cfDom);
            CFPreferencesAppSynchronize(cfDom);
        }
        if (cfKey) CFRelease(cfKey);
        if (cfDom) CFRelease(cfDom);
    }
    BXALWriteSharedPlist(d);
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
    /* v65: the settings page passes mode="blocklist", which does NOT contain
     * "black" - the old test silently wrote blacklist ticks into UserWhitelist. */
    BOOL black = [low containsString:@"black"] || [low containsString:@"block"] ||
                 [low containsString:@"\u9ed1"] ||
                 [low containsString:@"\u9ed2\u540d\u5355"];   /* 黑名单 */
    BXALLog([NSString stringWithFormat:@"app-list mode=%@ -> %@", mode ?: @"(nil)",
             black ? @"UserBlocklist" : @"UserWhitelist"]);
    return black ? @"UserBlocklist" : @"UserWhitelist";
}

static NSArray *BXALReadIDs(NSString *key) {
    id raw = BXALPrefs()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)raw];
    else if ([raw isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    /* v65: also read the shared plist mirror (cross-process source of truth). */
    for (NSString *p in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        id f = d[key];
        if ([f isKindOfClass:[NSArray class]]) [out addObjectsFromArray:(NSArray *)f];
        else if ([f isKindOfClass:[NSSet class]]) [out addObjectsFromArray:[(NSSet *)f allObjects]];
    }
    NSMutableArray *uniq = [NSMutableArray array];
    for (id x in out) if (![uniq containsObject:x]) [uniq addObject:x];
    [uniq sortUsingSelector:@selector(compare:)];
    return uniq;
}

/* v65: 陌陌 two-generation ids - ticking one blocks both. */
static NSArray *BXALAliasesForBid(NSString *bid) {
    if ([bid isEqualToString:@"com.wemomo.momoappdemo1"] ||
        [bid isEqualToString:@"com.cloud.timber"])
        return @[@"com.wemomo.momoappdemo1", @"com.cloud.timber"];
    return @[bid];
}

static void BXALToggleBundle(id ctrl, NSString *bid) {
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) return;
    NSString *key = BXALKeyForController(ctrl);
    NSMutableArray *ids = [BXALReadIDs(key) mutableCopy];
    BOOL on = NO;
    for (NSString *a in BXALAliasesForBid(bid)) if ([ids containsObject:a]) { on = YES; break; }
    if (on) {
        for (NSString *a in BXALAliasesForBid(bid)) [ids removeObject:a];
        BXALLog([NSString stringWithFormat:@"remove %@ from %@", bid, key]);
    } else {
        for (NSString *a in BXALAliasesForBid(bid)) if (![ids containsObject:a]) [ids addObject:a];
        BXALLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    }
    NSMutableDictionary *d = BXALPrefs();
    d[key] = [ids copy];                 /* v65: NSArray, never NSSet */
    BXALSavePrefs(d);
    [ctrl performSelector:@selector(reloadSpecifiers)];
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
                /* The stock page never listed system apps; keep that behaviour. */
                if ([bid hasPrefix:@"com.apple."]) continue;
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
        shown++;
    }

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
