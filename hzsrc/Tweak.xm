#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <mach-o/dyld.h>

/* HZUIEnhance — settings-page cleanup + diagnostic export for Hello 120Hz.
 *
 * 1) filters the promo / affiliate cells at the bottom of the settings page
 *    (QQ group, credits, Hello CPU, Hello keyboard AI, Hello Folder,
 *    Hello Memory Status, Hello Repo, "你好 插件", ...) by matching the
 *    RUN-TIME label (the binary stores strings obfuscated, but PSSpecifier
 *    exposes the clear label once the page is built).
 * 2) appends a "导出日志" (Export Log) button that produces a self-contained
 *    diagnostic report: frame-rate cap / preference domains / device+OS /
 *    loaded tweak modules, then shares it via UIActivityViewController.
 *
 * The dylib is injected ONLY into com.apple.Preferences. It never touches
 * any frame-rate hook, so 0hello120hz / 0aaa100hz keep their byte-identical
 * binaries and the 90/100 Hz behaviour is untouched.
 */

static NSString *const kHZLogFile = @"Hello120HzUI.log";

static void HZUILog(NSString *msg) {
    @try {
        NSString *dir = @"/var/mobile/Library/Logs";
        NSString *path = [dir stringByAppendingPathComponent:kHZLogFile];
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
            [NSDate date], msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        } else {
            [line writeToFile:path atomically:YES
                     encoding:NSUTF8StringEncoding error:nil];
        }
    } @catch (NSException *e) { /* never break settings */ }
}

/* ---------- specifier label reader (dynamic, no Preferences.framework link) ---------- */
static NSString *HZSpecLabel(id spec) {
    if (!spec) return nil;
    NSString *label = nil;
    @try {
        SEL nameSel = sel_registerName("name");
        if ([spec respondsToSelector:nameSel]) {
            id v = ((id (*)(id, SEL))objc_msgSend)(spec, nameSel);
            if ([v isKindOfClass:[NSString class]]) label = (NSString *)v;
        }
        if (!label.length) {
            SEL pkSel = sel_registerName("propertyForKey:");
            if ([spec respondsToSelector:pkSel]) {
                for (NSString *k in @[@"label", @"title", @"headerText"]) {
                    id v = ((id (*)(id, SEL, id))objc_msgSend)(spec, pkSel, k);
                    if ([v isKindOfClass:[NSString class]] && ((NSString *)v).length) {
                        label = (NSString *)v;
                        break;
                    }
                }
            }
        }
    } @catch (NSException *e) { /* ignore */ }
    return label;
}

/* Keywords that identify affiliate / promo cells. Matched case-insensitively
 * against the runtime label. Chinese terms are the primary signal; the ASCII
 * terms are kept because zqbb uses mixed labels (e.g. "Hello CPU (附赠)"). */
static NSArray *HZPromoKeywords(void) {
    return @[
        @"交流群", @"感谢支持", @"由 zqbb", @"由zqbb",
        @"附赠", @"键盘侠", @"管理文件夹", @"内存和线程",
        @"越狱源", @"你好 插件", @"你好插件",
        @"hello cpu", @"hello folder", @"hello memory",
        @"hello repo", @"hello keyboard", @"quickreply",
        @"加入 qq", @"join qq"
    ];
}

static BOOL HZIsPromoSpec(id spec) {
    NSString *label = HZSpecLabel(spec);
    if (!label.length) return NO;
    NSString *low = [label lowercaseString];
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
        NSDictionary *dom = [[NSUserDefaults standardUserDefaults]
            persistentDomainForName:domain];
        if (dom.count) {
            NSArray *keys = [[dom allKeys] sortedArrayUsingSelector:@selector(compare:)];
            for (NSString *k in keys) {
                [out appendFormat:@"    %@ = %@\n", k, [dom objectForKey:k]];
            }
        } else {
            [out appendString:@"    (no readable keys)\n"];
        }
    } @catch (NSException *e) {
        [out appendString:@"    (read error)\n"];
    }
    return out;
}

static NSString *HZLoadedModules(void) {
    NSMutableString *out = [NSMutableString string];
    NSMutableArray *wanted = [NSMutableArray arrayWithObjects:
        @"0hello120hz.dylib", @"0aaa100hz.dylib", @"0aaa90hz.dylib",
        @"0aaa90hz", @"HZUIEnhance.dylib", nil];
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
    for (NSString *w in wanted) {
        [found addObject:[NSString stringWithFormat:@"    absent  %@", w]];
    }
    [out appendString:[found componentsJoinedByString:@"\n"]];
    return out;
}

static NSString *HZBuildReport(void) {
    UIDevice *dev = [UIDevice currentDevice];
    NSMutableString *r = [NSMutableString string];
    [r appendString:@"==== Hello 120Hz 诊断报告 ====\n"];
    [r appendFormat:@"生成时间: %@\n", [NSDate date]];
    [r appendFormat:@"机型: %@\n", [dev model]];
    [r appendFormat:@"系统: %@ %@\n", [dev systemName], [dev systemVersion]];
    [r appendFormat:@"整合包: Hello120Hz 3.3.5 (90/100 由 hz100 统一提供)\n\n"];

    [r appendString:@"[当前帧率档位]\n"];
    CFPropertyListRef capRaw = CFPreferencesCopyAppValue(
        CFSTR("hzCap"), CFSTR("com.king.hz100"));
    NSInteger hzCap = capRaw && CFGetTypeID(capRaw) == CFNumberGetTypeID()
        ? [(__bridge NSNumber *)capRaw integerValue] : 0;
    if (capRaw) CFRelease(capRaw);
    [r appendFormat:@"    hz100 帧率上限 hzCap = %ld Hz\n", (long)hzCap];

    [r appendString:@"\n[偏好域 com.king.hz100]\n"];
    [r appendString:HZPrefDescription(@"com.king.hz100")];
    [r appendString:@"\n[偏好域 cn.zqbb.fix120hz]\n"];
    [r appendString:HZPrefDescription(@"cn.zqbb.fix120hz")];
    [r appendString:@"\n[偏好域 com.king.hz90 (已移除扩展, 仅看残留)]\n"];
    [r appendString:HZPrefDescription(@"com.king.hz90")];

    [r appendString:@"\n[已加载模块]\n"];
    [r appendString:HZLoadedModules()];

    [r appendString:@"\n[说明]\n"];
    [r appendString:@"    hzCap 即当前选中的刷新率上限; 90/100 档由 0aaa100hz 提供。\n"];
    [r appendString:@"    旧的 0aaa90hz 已从整合包移除以消除 90 档重复 hook 冲突。\n"];
    return r;
}

static void HZExportReport(id me) {
    @try {
        NSString *text = HZBuildReport();
        NSString *name = @"Hello120Hz诊断.txt";
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        if (![text writeToFile:tmp atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            HZUILog(@"export write failed");
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:tmp];
        UIActivityViewController *vc =
            [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                applicationActivities:nil];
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
        HZUILog([NSString stringWithFormat:@"exported report (%lu bytes)",
                 (unsigned long)text.length]);
    } @catch (NSException *e) {
        HZUILog([NSString stringWithFormat:@"export error %@", [e reason] ?: @"?"]);
    }
}

/* ---------- build an export button PSSpecifier dynamically ---------- */
static id HZMakeExportButton(id target) {
    Class PSSpecifierCls = objc_getClass("PSSpecifier");
    if (!PSSpecifierCls) return nil;
    SEL makeSel = sel_registerName("preferenceSpecifierNamed:target:set:get:detail:cell:edit:");
    if (![PSSpecifierCls respondsToSelector:makeSel]) return nil;
    id btn = nil;
    @try {
        // cell 4 = PSButtonCell in libpreference
        btn = ((id (*)(id, SEL, id, id, SEL, SEL, id, NSInteger, id))objc_msgSend)(
            PSSpecifierCls, makeSel,
            @"导出日志 (诊断报告)", target, NULL, NULL, nil, (NSInteger)4, nil);
        SEL setProp = sel_registerName("setProperty:forKey:");
        ((void (*)(id, SEL, id, id))objc_msgSend)(btn, setProp,
            @"bxHZExportReport:", @"action");
    } @catch (NSException *e) {
        HZUILog([NSString stringWithFormat:@"make button error %@", [e reason] ?: @"?"]);
        return nil;
    }
    return btn;
}

/* ---------- hook the settings controller ---------- */
%hook hello120hzPreRootListController

- (id)specifiers {
    id orig = %orig;
    HZUILog(@"specifiers hook fired");
    if (![orig isKindOfClass:[NSArray class]]) return orig;
    NSMutableArray *out = [NSMutableArray array];
    NSUInteger removed = 0;
    for (id spec in (NSArray *)orig) {
        if (HZIsPromoSpec(spec)) {
            removed++;
            HZUILog([NSString stringWithFormat:@"removed promo cell: %@", HZSpecLabel(spec)]);
            continue;
        }
        [out addObject:spec];
    }
    // append export button once (avoid duplicates if specifiers rebuilt)
    BOOL hasExport = NO;
    SEL nameSel = sel_registerName("name");
    for (id s in out) {
        @try {
            if ([s respondsToSelector:nameSel]) {
                id v = ((id (*)(id, SEL))objc_msgSend)(s, nameSel);
                if ([v isKindOfClass:[NSString class]] &&
                    [(NSString *)v rangeOfString:@"导出日志"].location != NSNotFound) {
                    hasExport = YES; break;
                }
            }
        } @catch (NSException *e) { /* ignore */ }
    }
    if (!hasExport) {
        id btn = HZMakeExportButton(self);
        if (btn) [out addObject:btn];
    }
    HZUILog([NSString stringWithFormat:@"specifiers: kept=%lu removed=%lu export=%d",
             (unsigned long)out.count, (unsigned long)removed, hasExport]);
    return out;
}

%new
- (void)bxHZExportReport:(id)sender {
    HZExportReport(self);
}

%end

/* ---------- ctor: retry %init until the preference bundle class is loaded ---------- */
static dispatch_once_t sOnceInit;
%ctor {
    @autoreleasepool {
        HZUILog(@"HZUIEnhance ctor (v3.3.5)");
        // The preference bundle class is lazy-loaded when the user opens the
        // page. Retry %init over the first ~60s and on every app-became-active.
        void (^tryInit)(void) = ^{
            if (objc_getClass("hello120hzPreRootListController")) {
                dispatch_once(&sOnceInit, ^{
                    %init;
                    HZUILog(@"%init done - hooked hello120hzPreRootListController");
                });
            }
        };
        tryInit();
        for (NSNumber *d in @[@0.2, @0.6, @1.2, @2.5, @4.0, @8.0, @15.0, @30.0, @60.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)(d.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                tryInit();
            });
        }
        [[NSNotificationCenter defaultCenter] addObserverForName:
            UIApplicationDidBecomeActiveNotification object:nil queue:nil
            usingBlock:^(NSNotification *note) { tryInit(); }];
    }
}
