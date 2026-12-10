#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <mach-o/dyld.h>
#import <Preferences/PSSpecifier.h>

/* HZUIEnhance v3.3.6 — settings-page cleanup + diagnostic export for Hello 120Hz.
 *
 * RELIABILITY REWRITE (v3.3.6):
 *   - hook PSListController.specifiers (a class that ALWAYS exists in the
 *     Preferences process), exactly like the proven BXAppListHook.xm pattern.
 *     We no longer rely on a late %init against the lazily-loaded
 *     hello120hzPreRootListController class — that was the reason the button
 *     never appeared and the page could crash.
 *   - build the export row with [PSSpecifier preferenceSpecifierNamed:...
 *     cell:PSButtonCell] using the REAL enum from <Preferences/PSSpecifier.h>
 *     instead of a hand-guessed `cell:4` magic number.
 *   - read a specifier's visible text via propertyForKey:/name/title/subtitle
 *     and by dumping its whole properties dict, so promo cells (custom
 *     HelloKbAISubtitle* classes) are actually matched.
 *   - inject the action method with class_addMethod onto the controller class
 *     so the button target always responds.
 *
 * It never touches any frame-rate hook; 0hello120hz / 0aaa100hz stay
 * byte-identical.
 */

static NSString *const kHZLogFile = @"Hello120HzUI.log";

static NSString *HZLogPath(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSMutableArray *cands = [NSMutableArray array];
        NSString *home = NSHomeDirectory() ?: @"/var/mobile";
        [cands addObject:[[home stringByAppendingPathComponent:@"Library"] stringByAppendingPathComponent:@"Logs"]];
        [cands addObject:@"/var/mobile/Library/Logs"];
        [cands addObject:@"/var/jb/var/mobile/Library/Logs"];
        for (NSString *dir in cands) {
            @try {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *p = [dir stringByAppendingPathComponent:kHZLogFile];
                if ([@"x" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                    cached = p; break;
                }
            } @catch (NSException *e) { /* try next */ }
        }
        if (!cached) cached = [NSTemporaryDirectory() stringByAppendingPathComponent:kHZLogFile];
    });
    return cached;
}

static void HZUILog(NSString *msg) {
    @try {
        NSString *path = HZLogPath();
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } else {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    } @catch (NSException *e) { /* never break settings */ }
}

/* ---------- specifier visible-text reader ---------- */
static NSString *HZSafeString(id v) {
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static NSString *HZSpecText(id spec) {
    NSMutableString *all = [NSMutableString string];
    if (!spec) return all;
    @try {
        for (NSString *sn in @[@"label", @"name", @"title", @"subtitle", @"footerText"]) {
            SEL s = sel_registerName([sn UTF8String]);
            if ([spec respondsToSelector:s]) {
                NSString *str = HZSafeString(((id (*)(id, SEL))objc_msgSend)(spec, s));
                if (str.length) [all appendFormat:@" %@", str];
            }
        }
        SEL ps = sel_registerName("properties");
        if ([spec respondsToSelector:ps]) {
            NSDictionary *props = ((id (*)(id, SEL))objc_msgSend)(spec, ps);
            if ([props isKindOfClass:[NSDictionary class]]) {
                for (id v in [props allValues]) {
                    NSString *str = HZSafeString(v);
                    if (str.length) [all appendFormat:@" %@", str];
                }
            }
        }
    } @catch (NSException *e) { /* ignore */ }
    return all;
}

static NSArray *HZPromoKeywords(void) {
    /* Keep these SPECIFIC enough that the real frame-rate rows
     * ("80 Hz"/"90 Hz"/"100 Hz"/"120 Hz"/"优选帧率"/"屏蔽异常") are never
     * removed. Only the affiliate/other-product cells match. */
    return @[
        @"交流群", @"感谢支持", @"by zqbb", @"来自 zqbb", @"由 zqbb",
        @"附赠", @"键盘侠", @"管理文件夹", @"内存和线程",
        @"越狱源", @"你好 插件", @"你好插件", @"欢迎加入", @"加入群",
        @"hello cpu", @"hello folder", @"hello memory", @"hello repo",
        @"hello keyboard", @"quickreply", @"hello cpu",
        @"telegram", @"跟着", @"作者", @"公众号"
    ];
}

static BOOL HZIsPromoSpec(id spec) {
    NSString *text = HZSpecText(spec);
    if (!text.length) return NO;
    NSString *low = [text lowercaseString];
    for (NSString *kw in HZPromoKeywords()) {
        if ([low rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound)
            return YES;
    }
    return NO;
}

/* ---------- diagnostic report ---------- */
static NSString *HZPrefDescription(NSString *domain) {
    NSMutableString *out = [NSMutableString string];
    @try {
        NSDictionary *dom = [[NSUserDefaults standardUserDefaults] persistentDomainForName:domain];
        if (dom.count) {
            NSArray *keys = [[dom allKeys] sortedArrayUsingSelector:@selector(compare:)];
            for (NSString *k in keys) [out appendFormat:@"    %@ = %@\n", k, [dom objectForKey:k]];
        } else {
            [out appendString:@"    (no readable keys)\n"];
        }
    } @catch (NSException *e) { [out appendString:@"    (read error)\n"]; }
    return out;
}

static NSString *HZLoadedModules(void) {
    NSMutableString *out = [NSMutableString string];
    NSMutableArray *wanted = [NSMutableArray arrayWithObjects:
        @"0hello120hz.dylib", @"0aaa100hz.dylib", @"0aaa90hz.dylib",
        @"HZUIEnhance.dylib", nil];
    NSMutableArray *found = [NSMutableArray array];
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *c = _dyld_get_image_name(i);
        if (!c) continue;
        NSString *img = [NSString stringWithUTF8String:c];
        for (NSString *w in wanted) {
            if ([img rangeOfString:w options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [found addObject:[NSString stringWithFormat:@"    LOADED  %@", img]];
                [wanted removeObject:w];
                break;
            }
        }
    }
    for (NSString *w in wanted) [found addObject:[NSString stringWithFormat:@"    absent  %@", w]];
    [out appendString:[found componentsJoinedByString:@"\n"]];
    return out;
}

static NSString *HZBuildReport(void) {
    UIDevice *dev = [UIDevice currentDevice];
    NSMutableString *r = [NSMutableString string];
    [r appendString:@"==== Hello 120Hz diag ====\n"];
    [r appendFormat:@"time: %@\n", [NSDate date]];
    [r appendFormat:@"device: %@\n", [dev model]];
    [r appendFormat:@"iOS: %@ %@\n", [dev systemName], [dev systemVersion]];
    [r appendString:@"package: Hello120Hz 3.3.6 (90/100 by com.king.hz100 only)\n\n"];

    [r appendString:@"[frame-rate cap]\n"];
    CFPropertyListRef capRaw = CFPreferencesCopyAppValue(CFSTR("hzCap"), CFSTR("com.king.hz100"));
    NSInteger hzCap = capRaw && CFGetTypeID(capRaw) == CFNumberGetTypeID()
        ? [(__bridge NSNumber *)capRaw integerValue] : 0;
    if (capRaw) CFRelease(capRaw);
    [r appendFormat:@"    com.king.hz100/hzCap = %ld\n", (long)hzCap];

    [r appendString:@"\n[com.king.hz100]\n"];
    [r appendString:HZPrefDescription(@"com.king.hz100")];
    [r appendString:@"\n[cn.zqbb.fix120hz]\n"];
    [r appendString:HZPrefDescription(@"cn.zqbb.fix120hz")];
    [r appendString:@"\n[com.king.hz90 (removed)]\n"];
    [r appendString:HZPrefDescription(@"com.king.hz90")];

    [r appendString:@"\n[loaded modules]\n"];
    [r appendString:HZLoadedModules()];
    [r appendString:@"\n[note]\n"];
    [r appendString:@"    0aaa90hz removed to stop duplicate frame-rate hook.\n"];
    [r appendString:@"    Select 90/100 to set hzCap; 80/120 stay native ProMotion.\n"];
    return r;
}

static void HZExportReport(id me) {
    @try {
        NSString *text = HZBuildReport();
        NSString *name = @"Hello120Hz诊断.txt";
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        if (![text writeToFile:tmp atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            HZUILog(@"export write failed"); return;
        }
        NSURL *url = [NSURL fileURLWithPath:tmp];
        UIActivityViewController *vc = [[UIActivityViewController alloc]
            initWithActivityItems:@[url] applicationActivities:nil];
        UIViewController *presenter = nil;
        if ([me isKindOfClass:[UIViewController class]]) presenter = (UIViewController *)me;
        if (!presenter) presenter = [[[UIApplication sharedApplication] keyWindow] rootViewController];
        if (!presenter) { HZUILog(@"export has no presenter"); return; }
        if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
            vc.popoverPresentationController.sourceView = presenter.view;
            vc.popoverPresentationController.sourceRect = CGRectMake(
                presenter.view.bounds.size.width/2,
                presenter.view.bounds.size.height-60, 1, 1);
        }
        [presenter presentViewController:vc animated:YES completion:nil];
        HZUILog([NSString stringWithFormat:@"exported report (%lu bytes)", (unsigned long)text.length]);
    } @catch (NSException *e) {
        HZUILog([NSString stringWithFormat:@"export error %@", [e reason] ?: @"?"]);
    }
}

/* ---------- build specifiers ---------- */
static BOOL HZArrayHasExport(NSArray *arr) {
    for (id s in arr) {
        @try {
            NSString *t = HZSpecText(s);
            if ([t rangeOfString:@"export"].location != NSNotFound ||
                [t rangeOfString:@"导出"].location != NSNotFound) return YES;
        } @catch (NSException *e) {}
    }
    return NO;
}

static NSArray *HZProcessSpecifiers(id me, NSArray *orig) {
    if (![orig isKindOfClass:[NSArray class]]) return orig;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:orig.count + 2];
    NSUInteger removed = 0;
    for (id spec in orig) {
        if (HZIsPromoSpec(spec)) {
            removed++;
            HZUILog([NSString stringWithFormat:@"removed promo cell: %@", HZSpecText(spec)]);
            continue;
        }
        [out addObject:spec];
    }
    if (!HZArrayHasExport(out)) {
        @try {
            PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"Diagnostics"];
            [group setProperty:@"Tap to export frame-rate diagnostic report."
                       forKey:@"footerText"];
            [out addObject:group];
            PSSpecifier *btn = [PSSpecifier preferenceSpecifierNamed:@"导出日志 (诊断报告)"
                                                             target:me
                                                                set:NULL
                                                                get:NULL
                                                             detail:nil
                                                               cell:PSButtonCell
                                                               edit:nil];
            [btn setProperty:@"bxHZExportReport:" forKey:@"action"];
            [out addObject:btn];
            HZUILog(@"export button appended");
        } @catch (NSException *e) {
            HZUILog([NSString stringWithFormat:@"make button error %@", [e reason] ?: @"?"]);
        }
    }
    HZUILog([NSString stringWithFormat:@"specifiers: kept=%lu removed=%lu total=%lu",
             (unsigned long)(out.count), (unsigned long)removed, (unsigned long)out.count]);
    return out;
}

/* ---------- ensure the action method exists on the controller class ---------- */
static void HZEnsureActionOnClass(Class cls) {
    if (!cls) return;
    SEL sel = sel_registerName("bxHZExportReport:");
    if (class_getInstanceMethod(cls, sel)) return;
    IMP imp = imp_implementationWithBlock(^(id me, id sender) { HZExportReport(me); });
    class_addMethod(cls, sel, imp, "v@:@");
    HZUILog([NSString stringWithFormat:@"action installed on %@", NSStringFromClass(cls)]);
}

/* ---------- hook PSListController.specifiers (always available) ---------- */
static void HZInstallSpecifiersHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class ps = objc_getClass("PSListController");
        if (!ps) { HZUILog(@"PSListController missing"); return; }
        Method m = class_getInstanceMethod(ps, sel_registerName("specifiers"));
        if (!m) { HZUILog(@"specifiers method missing"); return; }
        IMP orig = method_getImplementation(m);
        IMP imp = imp_implementationWithBlock(^NSArray *(id me) {
            @try {
                Class root = objc_getClass("hello120hzPreRootListController");
                if (root && [me isKindOfClass:root]) {
                    HZEnsureActionOnClass(root);
                    NSArray *o = ((NSArray *(*)(id, SEL))orig)(me, sel_registerName("specifiers"));
                    return HZProcessSpecifiers(me, o);
                }
            } @catch (NSException *e) {
                HZUILog([NSString stringWithFormat:@"spec hook error %@", [e reason] ?: @"?"]);
            }
            return ((NSArray *(*)(id, SEL))orig)(me, sel_registerName("specifiers"));
        });
        method_setImplementation(m, imp);
        HZUILog(@"v3.3.6 hooked PSListController.specifiers");
    });
}

%ctor {
    @autoreleasepool {
        HZUILog(@"HZUIEnhance ctor (v3.3.6)");
        HZInstallSpecifiersHook();
        /* the class is loaded lazily; poll so we also install the action
         * method as soon as the bundle registers (belt AND suspenders). */
        for (int i = 0; i < 40; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                Class root = objc_getClass("hello120hzPreRootListController");
                if (root) HZEnsureActionOnClass(root);
            });
        }
    }
}
