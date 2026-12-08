/*
 BXEdgeSwipeBack v2.0.0 - right-edge swipe back replacement.

 Replaces the broken UIScreenEdgePanGestureRecognizer implementation with a plain
 UIPanGestureRecognizer that starts only inside the right edge band. Delegates
 always allow simultaneous recognition, so the system edge/forward gesture can
 no longer swallow our recognizer.

 Back action is routed through the original BXRouter (+routeTap) when available,
 with a local pop/dismiss/webview fallback. No private headers, no method hooks.
*/

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <math.h>

static const char kBXInstalledKey = 'i';
static const char kBXStartKey = 's';
static const char kBXEdgeBandKey = 'e';
static const char kBXPanKey = 'p';
static NSString *const kBXDomain = @"com.colorblack.bottomx";
static CFAbsoluteTime sLastFire = 0;
static NSArray *sNotificationTokens = nil;

static void BXLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[BXEdgeSwipeBack] %@", msg);
}

static BOOL BXPrefBool(NSString *key, BOOL defaultValue) {
    if (!key.length) return defaultValue;

    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDomain) {
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            BOOL result = defaultValue;
            if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
                result = CFBooleanGetValue((CFBooleanRef)value);
            } else if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                int32_t n = 0;
                if (CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &n)) result = (n != 0);
            }
            CFRelease(value);
            CFRelease(cfKey);
            CFRelease(cfDomain);
            return result;
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);

    NSArray *paths = @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ];
    BOOL foundAnyFile = NO;
    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        foundAnyFile = YES;
        id obj = dict[key];
        if (obj) return [obj boolValue];
        break;
    }

    // If settings have never been persisted, let the gesture work out of the box.
    return foundAnyFile ? defaultValue : YES;
}

static double BXPrefDouble(NSString *key, double defaultValue) {
    if (!key.length) return defaultValue;

    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (cfKey && cfDomain) {
        CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
        if (value) {
            double result = defaultValue;
            if (CFGetTypeID(value) == CFNumberGetTypeID()) {
                if (!CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &result)) result = defaultValue;
            } else if (CFGetTypeID(value) == CFStringGetTypeID()) {
                result = [((__bridge NSString *)value) doubleValue];
            }
            CFRelease(value);
            CFRelease(cfKey);
            CFRelease(cfDomain);
            return result;
        }
    }
    if (cfKey) CFRelease(cfKey);
    if (cfDomain) CFRelease(cfDomain);

    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        id obj = dict[key];
        if (obj) return [obj doubleValue];
        break;
    }
    return defaultValue;
}

static double BXEdgeWidth(void) {
    double v = BXPrefDouble(@"EdgeSwipeEdgeWidth", 56.0);
    return MAX(24.0, MIN(v, 120.0));
}

static double BXTriggerDistance(void) {
    double v = BXPrefDouble(@"EdgeSwipeTriggerDistance", 52.0);
    return MAX(24.0, MIN(v, 160.0));
}

static double BXVelocityThreshold(void) {
    double v = BXPrefDouble(@"EdgeSwipeVelocityThreshold", 220.0);
    return MAX(80.0, MIN(v, 1200.0));
}

static BOOL BXDebugLog(void) {
    return BXPrefBool(@"DebugLog", NO);
}

static BOOL BXFeatureEnabled(void) {
    BOOL master = BXPrefBool(@"MasterEnabled", NO);
    BOOL edge = BXPrefBool(@"EdgeSwipeBackEnabled", YES);
    return master && edge;
}

static UIWindow *BXKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;
    for (UIWindow *w in [app windows]) {
        if (w && !w.hidden && w.isKeyWindow) return w;
    }
    return [app keyWindow];
}

static UINavigationController *BXFindNav(id vc, NSInteger depth) {
    if (!vc || depth > 12) return nil;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *nav = (UINavigationController *)vc;
        if (nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [(UIViewController *)vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) return nav;
    }
    if ([vc respondsToSelector:@selector(childViewControllers)]) {
        for (UIViewController *child in [(UIViewController *)vc childViewControllers]) {
            UINavigationController *nav = BXFindNav(child, depth + 1);
            if (nav) return nav;
        }
    }
    return nil;
}

static id BXTopViewController(void) {
    UIWindow *window = BXKeyWindow();
    id vc = [window rootViewController];
    NSInteger guard = 0;
    while (vc && [vc respondsToSelector:@selector(presentedViewController)] && guard++ < 32) {
        id next = [vc presentedViewController];
        if (!next) break;
        vc = next;
    }
    return vc;
}

static NSString *BXTopSnapshot(void) {
    id vc = BXTopViewController();
    NSMutableString *s = [NSMutableString string];
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        [s appendFormat:@"%p:%@|", vc, NSStringFromClass([vc class])];
        id next = nil;
        if ([vc respondsToSelector:@selector(presentedViewController)]) next = [vc presentedViewController];
        if (!next) break;
        vc = next;
    }
    UINavigationController *nav = BXFindNav([BXKeyWindow() rootViewController], 0);
    [s appendFormat:@"#%lu", (unsigned long)(nav ? nav.viewControllers.count : 0)];
    return s;
}

static void BXWKWebGoBack(UIView *view, NSInteger depth) {
    if (!view || depth > 12) return;
    if ([view isKindOfClass:[WKWebView class]]) {
        WKWebView *web = (WKWebView *)view;
        if ([web canGoBack]) {
            [web goBack];
            return;
        }
    }
    for (UIView *sub in [view subviews]) BXWKWebGoBack(sub, depth + 1);
}

static void BXFallbackBack(void) {
    UIWindow *window = BXKeyWindow();
    id top = BXTopViewController();

    UINavigationController *nav = BXFindNav(top, 0);
    if (nav) {
        [nav popViewControllerAnimated:YES];
        BXLog(@"fallback pop %@", NSStringFromClass([[nav topViewController] class]));
        return;
    }

    if ([top isKindOfClass:[UIViewController class]] && [top presentedViewController]) {
        [(UIViewController *)top dismissViewControllerAnimated:YES completion:nil];
        BXLog(@"fallback dismiss %@", NSStringFromClass([top class]));
        return;
    }

    BXWKWebGoBack(window, 0);
}

static Class BXDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXEdgePanV2Delegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) return NO;
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];
                CGFloat band = MIN((CGFloat)BXEdgeWidth(), width * 0.4);
                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(g, &kBXEdgeBandKey, @(band), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                BOOL ok = (p.x >= width - band);
                if (BXDebugLog()) BXLog(@"shouldBegin x=%.1f width=%.1f band=%.1f ok=%d", p.x, width, band, ok);
                return ok;
            } @catch (NSException *e) {
                BXLog(@"shouldBegin exception: %@", e);
                return NO;
            }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return YES;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");

        IMP reqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRequireFailureOfGestureRecognizer:),
                        reqIMP, "B@:@@");
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldBeRequiredToFailByGestureRecognizer:),
                        reqIMP, "B@:@@");

        objc_registerClassPair(cls);
    });
    return cls;
}

static id BXDelegate(void) {
    static id delegate = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = BXDelegateClass();
        if (c) delegate = [[c alloc] init];
    });
    return delegate;
}

static void BXHandlePan(UIPanGestureRecognizer *pan) {
    if (pan.state != UIGestureRecognizerStateEnded) return;

    UIView *view = [pan view];
    if (!view) return;

    CGPoint t = [pan translationInView:view];
    CGPoint v = [pan velocityInView:view];
    NSValue *startValue = objc_getAssociatedObject(pan, &kBXStartKey);
    CGPoint start = startValue ? [startValue CGPointValue] : [pan locationInView:view];

    BOOL fromRightEdge = NO;
    if (startValue) {
        CGFloat band = [(objc_getAssociatedObject(pan, &kBXEdgeBandKey) ?: @(56)) floatValue];
        fromRightEdge = (start.x >= CGRectGetWidth(view.bounds) - band);
    }

    double trigger = BXTriggerDistance();
    double velocityGate = BXVelocityThreshold();
    double minMove = MIN(28.0, trigger * 0.55);
    BOOL horizontal = (fabs(t.y) <= fabs(t.x) * 1.35 + 8.0);
    BOOL enough = (t.x <= -minMove && (fabs(t.x) >= trigger || v.x <= -velocityGate));
    if (!fromRightEdge || !horizontal || !enough) {
        if (BXDebugLog()) BXLog(@"ignore start=%.1f tx=%.1f ty=%.1f vx=%.1f trigger=%.1f velocity=%.1f",
                                start.x, t.x, t.y, v.x, trigger, velocityGate);
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFire < 0.35) return;
    sLastFire = now;

    if (!BXFeatureEnabled()) {
        BXLog(@"guard off, ignore");
        return;
    }

    Class router = objc_getClass("BXRouter");
    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

    NSString *before = BXTopSnapshot();
    if (router && [router respondsToSelector:@selector(routeTap)]) {
        BXLog(@"dispatch routeTap");
        ((void (*)(id, SEL))objc_msgSend)((id)router, @selector(routeTap));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSString *after = BXTopSnapshot();
            if ([before isEqualToString:after]) {
                BXLog(@"routeTap did not move page, using fallback");
                BXFallbackBack();
            }
        });
    } else {
        BXLog(@"dispatch fallback back");
        BXFallbackBack();
    }
}

static void BXInstallOnWindow(UIWindow *window) {
    if (![window isKindOfClass:[UIWindow class]]) return;
    if (objc_getAssociatedObject(window, &kBXInstalledKey)) return;

    id delegate = BXDelegate();
    if (!delegate) return;

    for (UIGestureRecognizer *g in [window gestureRecognizers]) {
        if ([g isKindOfClass:[UIPanGestureRecognizer class]] &&
            objc_getAssociatedObject(g, &kBXPanKey)) {
            objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
    [pan addTarget:delegate action:@selector(bx_handlePanV2:)];
    [pan setDelegate:delegate];
    [pan setCancelsTouchesInView:NO];
    [pan setDelaysTouchesBegan:NO];
    [pan setDelaysTouchesEnded:NO];
    objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window addGestureRecognizer:pan];
    objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXLog(@"installed pan on window %@", NSStringFromClass([window class]));
}

static void BXAddActionMethod(void) {
    Class cls = BXDelegateClass();
    if (!cls) return;
    IMP imp = imp_implementationWithBlock(^(id me, UIPanGestureRecognizer *pan) {
        BXHandlePan(pan);
    });
    class_addMethod(cls, @selector(bx_handlePanV2:), imp, "v@:@");
}

static void BXSweepWindows(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
    for (UIWindow *w in [app windows]) BXInstallOnWindow(w);
    UIWindow *key = BXKeyWindow();
    if (key) BXInstallOnWindow(key);
}

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.springboard"]) return;

        BXAddActionMethod();
        BXLog(@"init v2.0.0 bundle=%@", bid ?: @"?");

        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        NSOperationQueue *mainQueue = [NSOperationQueue mainQueue];
        NSMutableArray *tokens = [NSMutableArray array];

        [tokens addObject:[center addObserverForName:UIWindowDidBecomeKeyNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXInstallOnWindow((UIWindow *)[note object]);
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidBecomeActiveNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        [tokens addObject:[center addObserverForName:UIApplicationDidFinishLaunchingNotification
                                              object:nil queue:mainQueue
                                         usingBlock:^(NSNotification *note) {
            BXSweepWindows();
        }]];
        sNotificationTokens = [tokens copy];

        for (NSNumber *delay in @[@0.2, @1.0, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BXSweepWindows();
            });
        }
    }
}
