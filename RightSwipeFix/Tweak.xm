/*
 BXEdgeSwipeBack v3.0.0

 Two plain UIPanGestureRecognizers installed on every UIWindow:
   - right-edge mode: start inside the right edge band, swipe right -> left
   - global mode: start anywhere, swipe left -> right

 Both delegate back to the original Bottom-x white-bar action: BXRouter +routeTap.
 No private headers and no method hooks.

 Logs are appended to a real file so they can be found in a file manager:
   /var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   /var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log
   <app sandbox>/Documents/BXEdgeSwipeBack.log
*/

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <math.h>

static const char kBXInstalledKey = 'i';
static const char kBXStartKey     = 's';
static const char kBXModeKey      = 'm';
static const char kBXPanKey       = 'p';

static NSString *const kBXDomain = @"com.colorblack.bottomx";

static const NSInteger kBXModeEdge   = 1;
static const NSInteger kBXModeGlobal = 2;

/* Fixed tuning: no sliders needed. */
static const CGFloat kBXEdgeBand       = 56.0;
static const CGFloat kBXTriggerDistance = 52.0;
static const CGFloat kBXVelocityGate   = 220.0;

static CFAbsoluteTime sLastFire = 0;
static NSArray *sNotificationTokens = nil;

static BOOL BXDebugLog(void);

/* ---------------- logging ---------------- */

static BOOL BXAppendText(NSString *path, NSString *text) {
    if (!path.length) return NO;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    @try {
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        if (attr) {
            unsigned long long size = [attr[NSFileSize] unsignedLongLongValue];
            if (size > 256 * 1024) {
                /* rotate by truncating */
                if (![data writeToFile:path atomically:NO]) return NO;
                return YES;
            }
        } else if (![fm createFileAtPath:path contents:nil attributes:nil]) {
            return NO;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) return NO;
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

static NSString *BXLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *candidates = @[
            @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
            @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
            @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
            [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BXEdgeSwipeBack.log"]
        ];
        for (NSString *candidate in candidates) {
            if (BXAppendText(candidate, @"")) {
                path = candidate;
                break;
            }
        }
        if (!path) path = candidates.lastObject;
    });
    return path;
}

static void BXLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [[NSDate date] description], msg];
    NSString *p = BXLogPath();
    if (p) BXAppendText(p, line);
    if (BXDebugLog()) {
        NSLog(@"[BXEdgeSwipeBack] %@", msg);
    }
}

/* ---------------- preferences ---------------- */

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

    BOOL foundAnyFile = NO;
    for (NSString *path in @[
        @"/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.colorblack.bottomx.plist",
        @"/var/jb/private/var/mobile/Library/Preferences/com.colorblack.bottomx.plist"
    ]) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict) continue;
        foundAnyFile = YES;
        id obj = dict[key];
        if (obj) return [obj boolValue];
        break;
    }
    return foundAnyFile ? defaultValue : YES;
}

static BOOL BXDebugLog(void) {
    return BXPrefBool(@"DebugLog", NO);
}

static BOOL BXMasterEnabled(void) {
    return BXPrefBool(@"MasterEnabled", NO);
}

static BOOL BXEdgeEnabled(void) {
    return BXMasterEnabled() && BXPrefBool(@"EdgeSwipeBackEnabled", YES);
}

static BOOL BXGlobalEnabled(void) {
    return BXMasterEnabled() && BXPrefBool(@"GlobalSwipeBackEnabled", YES);
}

/* ---------------- helpers ---------------- */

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

/* ---------------- delegate ---------------- */

static Class BXDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "BXEdgePanV3Delegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return NO;
                NSNumber *modeNum = objc_getAssociatedObject(g, &kBXModeKey);
                NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
                BOOL enabled = (mode == kBXModeGlobal) ? BXGlobalEnabled() : BXEdgeEnabled();
                if (!enabled) return NO;

                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) return NO;
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];
                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                BOOL ok = YES;
                if (mode == kBXModeEdge) {
                    CGFloat band = MIN(kBXEdgeBand, width * 0.4);
                    ok = (p.x >= width - band);
                    if (BXDebugLog()) BXLog(@"shouldBegin edge x=%.1f width=%.1f band=%.1f ok=%d",
                                            p.x, width, band, ok);
                } else {
                    if (BXDebugLog()) BXLog(@"shouldBegin global x=%.1f y=%.1f", p.x, p.y);
                }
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

/* ---------------- gesture action ---------------- */

static void BXHandlePan(UIPanGestureRecognizer *pan) {
    if (pan.state != UIGestureRecognizerStateEnded) return;

    NSNumber *modeNum = objc_getAssociatedObject(pan, &kBXModeKey);
    NSInteger mode = modeNum ? [modeNum integerValue] : kBXModeEdge;
    BOOL isGlobal = (mode == kBXModeGlobal);

    if (isGlobal ? !BXGlobalEnabled() : !BXEdgeEnabled()) return;

    UIView *view = [pan view];
    if (!view) return;

    CGPoint t = [pan translationInView:view];
    CGPoint v = [pan velocityInView:view];
    NSValue *startValue = objc_getAssociatedObject(pan, &kBXStartKey);
    CGPoint start = startValue ? [startValue CGPointValue] : [pan locationInView:view];

    BOOL horizontal = (fabs(t.y) <= fabs(t.x) * 1.35 + 8.0);
    BOOL dirOK = isGlobal ? (t.x >= kBXTriggerDistance * 0.55)
                          : (t.x <= -kBXTriggerDistance * 0.55);
    BOOL fastEnough = isGlobal ? (v.x >= kBXVelocityGate) : (v.x <= -kBXVelocityGate);
    BOOL enough = dirOK && (fabs(t.x) >= kBXTriggerDistance || fastEnough);

    if (!isGlobal && startValue) {
        CGFloat band = MIN(kBXEdgeBand, CGRectGetWidth(view.bounds) * 0.4);
        if (start.x < CGRectGetWidth(view.bounds) - band) enough = NO;
    }

    if (!horizontal || !enough) {
        if (BXDebugLog()) {
            BXLog(@"ignore mode=%ld start=%.1f tx=%.1f ty=%.1f vx=%.1f",
                  (long)mode, start.x, t.x, t.y, v.x);
        }
        return;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - sLastFire < 0.25) return;
    sLastFire = now;

    BXLog(@"recognize mode=%@ tx=%.1f vx=%.1f",
          isGlobal ? @"global" : @"edge", t.x, v.x);

    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

    /*
     * Call the white-bar action exactly once and nothing else.
     * Any extra "did the page move?" check fires while the pop animation is
     * still in flight, so the snapshot looks unchanged and we pop a second
     * time. That is what made the gesture jump several levels at once.
     * BXRouter +routeTap is the same code path as a real home-indicator tap,
     * so it already walks back one level at a time.
     */
    Class router = objc_getClass("BXRouter");
    if (router && [router respondsToSelector:@selector(routeTap)]) {
        BXLog(@"dispatch routeTap (single step)");
        ((void (*)(id, SEL))objc_msgSend)((id)router, @selector(routeTap));
    } else {
        BXLog(@"BXRouter missing, dispatch one-step fallback");
        BXFallbackBack();
    }
}

static void BXAddActionMethod(void) {
    Class cls = BXDelegateClass();
    if (!cls) return;
    IMP imp = imp_implementationWithBlock(^(id me, UIPanGestureRecognizer *pan) {
        BXHandlePan(pan);
    });
    class_addMethod(cls, @selector(bx_handlePanV3:), imp, "v@:@");
}

/* ---------------- window installation ---------------- */

static void BXInstallOnWindow(UIWindow *window) {
    if (![window isKindOfClass:[UIWindow class]]) return;
    if (objc_getAssociatedObject(window, &kBXInstalledKey)) return;

    id delegate = BXDelegate();
    if (!delegate) return;

    BOOL hasEdge = NO;
    BOOL hasGlobal = NO;
    for (UIGestureRecognizer *g in [window gestureRecognizers]) {
        if (!objc_getAssociatedObject(g, &kBXPanKey)) continue;
        NSNumber *m = objc_getAssociatedObject(g, &kBXModeKey);
        if (m && [m integerValue] == kBXModeGlobal) hasGlobal = YES;
        else hasEdge = YES;
    }

    if (!hasEdge) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        [pan setCancelsTouchesInView:NO];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeEdge), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    if (!hasGlobal) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] init];
        [pan addTarget:delegate action:@selector(bx_handlePanV3:)];
        [pan setDelegate:delegate];
        [pan setCancelsTouchesInView:NO];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeGlobal), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXLog(@"installed pans on window %@ edge=%d global=%d",
          NSStringFromClass([window class]), hasEdge, hasGlobal);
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
        BXLog(@"init v3.0.0 bundle=%@", bid ?: @"?");
        BXLog(@"log file: %@", BXLogPath());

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
