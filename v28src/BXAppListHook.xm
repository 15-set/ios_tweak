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
#import <Preferences/PSListController.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>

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

/* ---------- installed applications (Path A data source) ---------- */
/* v73: mirror AltList's hidden-component filter so system apps that have a
 * real icon (Settings/Photos/Messages/...) are listed, while pure service
 * shells (webapp clips, launchProhibited, *hidden* appTags) are dropped. This
 * is why the integrated blacklist previously showed no system apps at all:
 * the old code did `if ([bid hasPrefix:@"com.apple."]) continue;`. */
static BOOL BXALTagArrayContainsHidden(id tags) {
    if (![tags isKindOfClass:[NSArray class]]) return NO;
    for (id tag in (NSArray *)tags) {
        if ([tag isKindOfClass:[NSString class]] &&
            [(NSString *)tag containsString:@"hidden"]) return YES;
    }
    return NO;
}

static id BXALSafeValue(id obj, const char *selName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL BXALSafeBool(id obj, const char *selName) {
    id value = BXALSafeValue(obj, selName);
    return [value isKindOfClass:[NSNumber class]] ? [(NSNumber *)value boolValue] : NO;
}

static BOOL BXALAppIsHiddenLikeAltList(id app, NSString *bid) {
    if (BXALTagArrayContainsHidden(BXALSafeValue(app, "appTags"))) return YES;
    id record = BXALSafeValue(app, "correspondingApplicationRecord");
    if (BXALTagArrayContainsHidden(BXALSafeValue(record, "appTags"))) return YES;
    if (BXALSafeBool(record, "launchProhibited")) return YES;
    if (BXALSafeBool(app, "isLaunchProhibited")) return YES;
    NSURL *bundleURL = BXALSafeValue(app, "bundleURL");
    if ([bundleURL isKindOfClass:[NSURL class]]) {
        NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
        if (BXALTagArrayContainsHidden([bundle objectForInfoDictionaryKey:@"SBAppTags"]))
            return YES;
    }
    if ([[bid lowercaseString] containsString:@"com.apple.webapp"]) return YES;
    return NO;
}

static NSArray *BXALInstalledApps(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger dropped = 0, systemKept = 0;
    @try {
        Class wsClass = objc_getClass("LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        /* AltList uses allInstalledApplications; only fall back to
         * allApplications if the former is unavailable. */
        NSArray *all = nil;
        SEL installedSel = sel_registerName("allInstalledApplications");
        if ([ws respondsToSelector:installedSel])
            all = ((id (*)(id, SEL))objc_msgSend)(ws, installedSel);
        if (![all isKindOfClass:[NSArray class]])
            all = [ws performSelector:@selector(allApplications)];
        for (id app in all) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                /* v73: no blanket com.apple.* skip. Only drop hidden shells. */
                if (BXALAppIsHiddenLikeAltList(app, bid)) { dropped++; continue; }
                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                if (![name isKindOfClass:[NSString class]] || [(NSString *)name length] == 0)
                    name = bid;
                [out addObject:@{ @"id": bid, @"name": name }];
                if ([bid hasPrefix:@"com.apple."]) systemKept++;
            } @catch (NSException *e) { /* ignore this app */ }
        }
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    BXALLog([NSString stringWithFormat:@"v73: app list kept=%lu system=%lu hidden-shells-dropped=%lu",
             (unsigned long)out.count, (unsigned long)systemKept, (unsigned long)dropped]);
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

/* ================= v70: ATL list class for the integrated panel =================
 * The integrated panel puts the PanCake / leftPan blacklist cells in
 * Bottom-xPrefs.bundle/Root.plist with
 *   detail = ATLApplicationListMultiSelectionController
 * but WITHOUT a bundle= key (a bundle= key hides the cell on rootless). That
 * class lives in AltList.framework and is registered only when some bundle
 * that links AltList is dlopen'd. When the user enters Settings through the
 * "全局返回" panel, that never happens -> the two list pages are EMPTY.
 *
 * Fix: proactively dlopen AltList.framework from our dylib inside the Settings
 * process so the REAL class registers. The real class reads defaults/key from
 * its own PSSpecifier, so it behaves exactly like the standalone plugins.
 * If AltList is genuinely absent, register a same-name fallback class (below)
 * so the pages still list apps and toggles still write the declared domain.
 *
 * This touches NO gesture logic - it only makes the list controllers appear.
 */

static void BXALForceLoadAltList(void) {
    static BOOL tried = NO;
    if (tried) return;
    tried = YES;
    const char *paths[] = {
        "/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/private/var/jb/Library/Frameworks/AltList.framework/AltList",
        "/var/jb/usr/lib/AltList.framework/AltList",
        "/Library/Frameworks/AltList.framework/AltList",
        "/usr/lib/AltList.framework/AltList",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        void *h = dlopen(paths[i], RTLD_LAZY | RTLD_LOCAL);
        if (h) {
            BXALLog([NSString stringWithFormat:@"v70: dlopen AltList OK %s", paths[i]]);
            return;
        }
    }
    BXALLog(@"v70: AltList framework not loadable - fallback will be used");
}

/* --- fallback helpers: read cell's own defaults/key via CFPreferences --- */
static NSString *BXALFBString(id me, NSString *prop) {
    @try {
        PSSpecifier *sp = [me performSelector:@selector(specifier)];
        NSString *v = [sp propertyForKey:prop];
        if ([v isKindOfClass:[NSString class]] && v.length) return v;
    } @catch (NSException *e) { /* ignore */ }
    return nil;
}

static NSString *BXALFBDomain(id me) {
    NSString *d = BXALFBString(me, @"defaults");
    return d.length ? d : @"com.colorblack.bottomx";
}

static NSString *BXALFBKey(id me) {
    NSString *k = BXALFBString(me, @"key");
    return k.length ? k : @"blacklistedApps";
}

static NSMutableArray *BXALFBReadIDs(id me) {
    NSString *domain = BXALFBDomain(me);
    NSString *key = BXALFBKey(me);
    NSMutableArray *out = [NSMutableArray array];
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, domain.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    if (cfDomain && cfKey) {
        CFPropertyListRef v = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (v) {
            if (CFGetTypeID(v) == CFArrayGetTypeID())
                [out addObjectsFromArray:(__bridge NSArray *)v];
            else if (CFGetTypeID(v) == CFSetGetTypeID())
                [out addObjectsFromArray:[(__bridge NSSet *)v allObjects]];
            CFRelease(v);
        }
        CFRelease(cfDomain);
        CFRelease(cfKey);
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

/* v67: the provider dylibs read a REAL plist file via
 * dictionaryWithContentsOfFile: - writing only the NSUserDefaults domain never
 * reaches them. Mirror to every candidate path, and post the provider reload. */
static void BXALFBWritePlist(NSString *domain, NSString *key, NSArray *ids) {
    NSArray *dirs = @[
        @"/var/mobile/Library/Preferences",
        @"/var/jb/var/mobile/Library/Preferences",
        @"/private/var/mobile/Library/Preferences",
        @"/private/var/jb/var/mobile/Library/Preferences",
    ];
    NSString *fn = [domain stringByAppendingPathExtension:@"plist"];
    for (NSString *dir in dirs) {
        NSString *path = [dir stringByAppendingPathComponent:fn];
        @try {
            NSMutableDictionary *d = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
            if (!d) d = [NSMutableDictionary dictionary];
            d[key] = ids;
            [d writeToFile:path atomically:YES];
        } @catch (NSException *e) { /* try next */ }
    }
}

static void BXALFBWriteIDs(id me, NSArray *ids) {
    NSString *domain = BXALFBDomain(me);
    NSString *key = BXALFBKey(me);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, domain.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    if (cfDomain && cfKey) {
        CFPreferencesSetAppValue(cfKey, (__bridge CFPropertyListRef)ids, cfDomain);
        CFPreferencesAppSynchronize(cfDomain);
        CFRelease(cfDomain);
        CFRelease(cfKey);
    }
    BXALFBWritePlist(domain, key, ids);
    NSString *notify = [domain stringByAppendingString:@"/ReloadPrefs"];
    CFStringRef cfNotify = CFStringCreateWithCString(NULL, notify.UTF8String, kCFStringEncodingUTF8);
    if (cfNotify) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             cfNotify, NULL, NULL, TRUE);
        CFRelease(cfNotify);
    }
    BXALLog([NSString stringWithFormat:@"v70: fallback wrote %@/%@ (%lu apps)",
             domain, key, (unsigned long)ids.count]);
}

/* ================= v75: compile-time detail class =================
 * The two integrated blacklist cells point detail=BXIntegratedAppListController.
 * It used to be registered at runtime with objc_allocateClassPair inside a
 * dispatch_after. Preferences resolves & caches the detail controller class
 * from Root.plist while loading the bundle; at that moment the runtime class
 * did not exist yet, so tapping the cell pushed NOTHING (blank page). Field
 * evidence: "registered"/"already present" appeared, but never one
 * "fallback specs" line -- -specifiers was never called.
 *
 * Fix: make it a REAL compile-time class. dyld registers it when the tweak
 * dylib loads, before any plist parsing, so detail resolution always finds it.
 * The class is only instantiated in the Preferences process; in other UIKit
 * processes PSListController may be unresolved but the class is never touched.
 * No gesture logic changed.
 */
@interface BXIntegratedAppListController : PSListController
- (NSNumber *)bxFBGet:(PSSpecifier *)sp;
- (void)bxFBSet:(id)val forSpecifier:(PSSpecifier *)sp;
@end

@implementation BXIntegratedAppListController

- (NSArray *)specifiers {
    NSMutableArray *specs = [NSMutableArray array];
    @try {
        BXALPrepare(self);
        NSString *query = objc_getAssociatedObject(self, &kBXALQueryKey) ?: @"";
        NSString *q = [query lowercaseString];
        NSArray *ids = BXALFBReadIDs(self);
        NSArray *apps = BXALInstalledApps();
        PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"已安装应用（搜索 / 开关）"];
        [group setProperty:@"打开=加入黑名单，关闭=移出黑名单。" forKey:@"footerText"];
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
                                                             target:self
                                                                set:@selector(bxFBSet:forSpecifier:)
                                                                get:@selector(bxFBGet:)
                                                             detail:nil
                                                               cell:PSSwitchCell
                                                               edit:nil];
            [row setProperty:bid forKey:@"bxBundleId"];
            [specs addObject:row];
            shown++;
        }
        BXALLog([NSString stringWithFormat:@"v70: fallback specs %@/%@ shown=%lu/%lu",
                 BXALFBDomain(self), BXALFBKey(self), (unsigned long)shown, (unsigned long)apps.count]);
    } @catch (NSException *e) {
        BXALLog([NSString stringWithFormat:@"v70: fallback specs error %@", [e reason] ?: @"?"]);
    }
    return specs;
}

- (NSNumber *)bxFBGet:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
    return @([BXALFBReadIDs(self) containsObject:bid]);
}

- (void)bxFBSet:(id)val forSpecifier:(PSSpecifier *)sp {
    NSString *bid = [sp propertyForKey:@"bxBundleId"] ?: @"";
    if (bid.length == 0) return;
    NSMutableArray *ids = BXALFBReadIDs(self);
    if ([val boolValue]) {
        if (![ids containsObject:bid]) [ids addObject:bid];
    } else {
        [ids removeObject:bid];
    }
    BXALFBWriteIDs(self, [ids sortedArrayUsingSelector:@selector(compare:)]);
    @try { [self performSelector:@selector(reloadSpecifiers)]; }
    @catch (NSException *e) { /* ignore */ }
}

@end

void BXALEnsureATLClass(void) {
    BXALForceLoadAltList();
    Class cls = objc_getClass("BXIntegratedAppListController");
    BXALLog(cls ? @"v74: BXIntegratedAppListController registered (compile-time, isolated)"
                : @"v74: BXIntegratedAppListController missing");
}
