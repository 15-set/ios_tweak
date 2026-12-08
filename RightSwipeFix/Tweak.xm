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
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdarg.h>
#include <math.h>

static const char kBXInstalledKey   = 'i';
static const char kBXStartKey       = 's';
static const char kBXModeKey        = 'm';
static const char kBXPanKey         = 'p';
static const char kBXScrollViewKey  = 'c';
static const char kBXStartOffsetKey = 'o';
static const char kBXHitVCKey       = 'h';
static const char kBXConsumedKey    = 'n';  /* this physical gesture already produced a decision */

static NSString *const kBXDomain = @"com.colorblack.bottomx";

static const NSInteger kBXModeEdge   = 1;
static const NSInteger kBXModeGlobal = 2;

/* Fixed tuning: no sliders needed. */
static const CGFloat kBXEdgeBand        = 56.0;
static const CGFloat kBXTriggerDistance = 52.0;  /* original feel restored (was 90 in v7) */
static const CGFloat kBXVelocityGate    = 220.0; /* original velocity gate restored */
static const CGFloat kBXDirectionRatio  = 1.35;  /* mild horizontal-dominance hint, not a hard gate */

/* v15: a quick follow-up swipe must not be swallowed. Two changes:
 * 1) fire on Changed as soon as the finger crosses this shorter gate, so a
 *    fast short swipe returns immediately instead of being dropped until the
 *    longer 52px gate is reached on a later Changed/Ended callback.
 * 2) shorten the pop/dismiss animation so the next swipe is accepted sooner. */
static const CGFloat kBXChangedTriggerDist = 36.0;
static const NSTimeInterval kBXPopDuration = 0.08;

static CFAbsoluteTime sLastFire = 0;
/* v23: edge pan and global pan both see the same physical swipe. With global
 * accepting left swipes too, one left swipe fired BOTH pans (field log:
 * edge pop, 16x cooldown ignore, then global pop 0.15s later = two levels).
 * Remember which pan fired so a DIFFERENT pan cannot add a second level. */
static UIPanGestureRecognizer *sLastFirePan = nil;
static CFAbsoluteTime sOurPopAt = 0;   /* when WE started a pop: ignore our own transition */
static NSArray *sNotificationTokens = nil;
static UIPanGestureRecognizer *sCurrentPan = nil;
static NSTimer *sSettingsTimer = nil;
BOOL BXInstallSettingsHook(void);  /* SettingsHook.xm, compiled into this dylib */

/* One physical swipe must never produce two back steps. The old 0.8s value
 * was a leftover from when "two levels" was blamed on gesture stacking; the
 * real cause (popping the outer nav) was fixed in v11. 0.8s was longer than a
 * normal follow-up swipe (~0.6-0.7s), so consecutive backs felt laggy. 0.15s
 * is far below human swipe cadence - consecutive backs feel continuous - yet
 * still blocks two pan recognizers ending in the same instant from firing
 * twice. */
static const NSTimeInterval kBXBackCooldown = 0.15;

static BOOL BXDebugLog(void);
static BOOL BXIsMessagesApp(void);  /* v20: defined below, used by back-yield logic */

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

/* CFPreferences works from inside every app sandbox, unlike
 * NSUserDefaults persistentDomainForName. The settings hook writes the same
 * domain with NSUserDefaults while running in Preferences, which is able to
 * see the global domain. */
static id BXCFCopyValue(NSString *key) {
    if (!key.length) return nil;
    CFStringRef cfKey = CFStringCreateWithCString(NULL, key.UTF8String, kCFStringEncodingUTF8);
    CFStringRef cfDomain = CFStringCreateWithCString(NULL, kBXDomain.UTF8String, kCFStringEncodingUTF8);
    if (!cfKey || !cfDomain) {
        if (cfKey) CFRelease(cfKey);
        if (cfDomain) CFRelease(cfDomain);
        return nil;
    }
    CFPropertyListRef value = CFPreferencesCopyAppValue(cfKey, cfDomain);
    CFRelease(cfKey);
    CFRelease(cfDomain);
    return value ? CFBridgingRelease(value) : nil;
}

static NSSet *BXIDSet(NSString *key) {
    id raw = BXCFCopyValue(key);
    if ([raw isKindOfClass:[NSSet class]]) return (NSSet *)raw;
    if ([raw isKindOfClass:[NSArray class]]) return [NSSet setWithArray:(NSArray *)raw];
    return nil;
}

/* v21: make 生效模式 real. WhitelistOnly = only manually added Bundle IDs;
 * BlocklistOnly = all apps except manually added ones; Global = all apps.
 * A cracked/re-signed IPA keeps working as long as its CURRENT bundle id is
 * used (add that id in the settings page if whitelist mode is active). */
static BOOL BXAppAllowed(void) {
    id modeObj = BXCFCopyValue(@"EffectiveMode");
    NSString *mode = [modeObj isKindOfClass:[NSString class]] ? (NSString *)modeObj : @"Global";
    if ([mode isEqualToString:@"WhitelistOnly"] || [mode isEqualToString:@"BlocklistOnly"]) {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSSet *set = BXIDSet([mode isEqualToString:@"WhitelistOnly"] ? @"UserWhitelist" : @"UserBlocklist");
        BOOL inSet = [set containsObject:bid];
        return [mode isEqualToString:@"WhitelistOnly"] ? inSet : !inSet;
    }
    return YES;
}

static BOOL BXMasterEnabled(void) {
    return BXPrefBool(@"MasterEnabled", NO);
}

static BOOL BXEdgeEnabled(void) {
    return BXMasterEnabled() && BXAppAllowed() && BXPrefBool(@"EdgeSwipeBackEnabled", YES);
}

static BOOL BXGlobalEnabled(void) {
    return BXMasterEnabled() && BXAppAllowed() && BXPrefBool(@"GlobalSwipeBackEnabled", YES);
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

/* Descend to the VC actually on screen, through BOTH navigation stacks and
 * presented VCs. The old version only followed presentedViewController, so in
 * Settings it stopped at the OUTER UINavigationController (whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController]) and BXFindNav popped that
 * outer stack - removing the whole inner PSUIPrefsRootController at once. That
 * is the "returns two levels" the field log showed: stack=3 inner nav vanished
 * and the outer nav dropped 2 -> 1 in a single swipe. */
static id BXTopViewController(void) {
    UIWindow *window = BXKeyWindow();
    id vc = [window rootViewController];
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        id next = nil;
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UINavigationController *nav = (UINavigationController *)vc;
            next = [nav visibleViewController];
            if (!next) next = [nav topViewController];
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            next = [(UITabBarController *)vc selectedViewController];
        }
        if (!next && [vc respondsToSelector:@selector(presentedViewController)]) {
            next = [(UIViewController *)vc presentedViewController];
        }
        if (!next || next == vc) break;
        vc = next;
    }
    return vc;
}

static BOOL BXWKWebGoBack(UIView *view, NSInteger depth) {
    if (!view || depth > 12) return NO;
    if ([view isKindOfClass:[WKWebView class]]) {
        WKWebView *web = (WKWebView *)view;
        if ([web canGoBack]) {
            [web goBack];
            return YES;
        }
    }
    for (UIView *sub in [view subviews]) {
        if (BXWKWebGoBack(sub, depth + 1)) return YES;
    }
    return NO;
}

/* v18: UIKit's animated pop keeps the navigation view interaction-disabled for
 * its whole ~0.35s transition. In the v16 log the second swipe was never
 * rejected by our cooldown or transition guard - it simply arrived about a
 * second later, because the first page was still animating and ignoring touch.
 * Change the stack immediately and paint a short layer animation instead: a
 * CoreAnimation transition does not block the next gesture, so consecutive
 * backs stay usable while the previous page is still visually settling.
 * v18: use a cheap cross-fade instead of a full-layer push; the push snapshot
 * looked choppy when the device was forced to 120Hz. */
static void BXQuickBackAnimation(UIView *view, NSString *type, NSString *subtype) {
    if (!view || !view.layer) return;
    CATransition *tr = [CATransition animation];
    tr.type = type;
    tr.subtype = subtype;
    tr.duration = kBXPopDuration;
    tr.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    tr.removedOnCompletion = YES;
    [view.layer addAnimation:tr forKey:@"bxQuickBack"];
}

/* Find the deepest UIScrollView under a point (window coordinates). We record
 * it at gesture-begin and later compare its contentOffset: if the list really
 * scrolled, this pan was a scroll, not a back swipe. This kills the "slight
 * diagonal while scrolling fires global back" problem without making the
 * swipe itself longer or harder to trigger. */
static UIScrollView *BXScrollViewUnderPoint(UIView *root, CGPoint pInWindow,
                                            UIView *refWindow, NSInteger depth) {
    if (!root || depth > 24) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    UIScrollView *deepest = [root isKindOfClass:[UIScrollView class]] ? (UIScrollView *)root : nil;
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIScrollView *found = BXScrollViewUnderPoint(sub, pInWindow, refWindow, depth + 1);
        if (found) return found;
    }
    return deepest;
}

/*
 * Did the system's own interactive-pop (or any other transition) already start
 * moving the page? The global swipe is left->right, the same direction as
 * UINavigationController's interactivePopGestureRecognizer, so one physical
 * swipe can be consumed by BOTH. When that happens the system pops one level
 * and BXPerformBack pops another -> two levels at once. Bail out completely
 * while a transition is in flight so one swipe always equals one level.
 */
static BOOL BXTransitionInFlight(void) {
    id top = BXTopViewController();
    if (!top) return NO;

    /* v16: the ONLY transition we must genuinely yield to is the SYSTEM's
     * interactive pop gesture being actively dragged by the user's finger.
     * That is what can pop a level on its own and double-pop with ours.
     *
     * v15 wrongly treated any non-nil transitionCoordinator as a blocker and
     * used a 0.35s "our own pop" time window. When a page's transition ran a
     * little longer, the follow-up swipe landed just outside that window, got
     * classified as "transition in flight" and was silently dropped -> the
     * user had to swipe again, which felt like a pause only between the 1st
     * and 2nd back. Checking the gesture's live state has no timing window at
     * all, so our own fast pop can never block the next back. */
    UINavigationController *nav = BXFindNav(top, 0);
    if (!nav && [top isKindOfClass:[UIViewController class]]) {
        UIViewController *uivc = (UIViewController *)top;
        if ([uivc respondsToSelector:@selector(navigationController)]) {
            UINavigationController *nc = [uivc navigationController];
            if ([nc isKindOfClass:[UINavigationController class]]) nav = nc;
        }
    }
    if (nav) {
        @try {
            UIGestureRecognizer *ipg = [nav interactivePopGestureRecognizer];
            if (ipg && (ipg.state == UIGestureRecognizerStateBegan ||
                        ipg.state == UIGestureRecognizerStateChanged)) {
                return YES;  /* system pop actively tracking a finger: yield */
            }
        } @catch (NSException *e) {
            /* ignore */
        }
    }

    /* A covering VC being dismissed by something else (not our pop) still
     * warrants a yield. Ignore dismissals we just caused ourselves. */
    CFAbsoluteTime ourPopAge = CFAbsoluteTimeGetCurrent() - sOurPopAt;
    BOOL ourOwnTransition = (sOurPopAt > 0 && ourPopAge >= 0 && ourPopAge < 0.8);
    id vc = top;
    NSInteger guard = 0;
    while (vc && guard++ < 32) {
        if ([vc isKindOfClass:[UIViewController class]]) {
            UIViewController *uivc = (UIViewController *)vc;
            if ([uivc isBeingDismissed] && !ourOwnTransition) return YES;
        }
        if (![vc respondsToSelector:@selector(presentingViewController)]) break;
        id p = [(UIViewController *)vc presentingViewController];
        if (!p) break;
        vc = p;
    }
    return NO;
}

/* NOTE: we deliberately do NOT disable the system's interactivePopGestureRecognizer.
 * The field log proved the "two levels" came from popping the OUTER nav (fixed
 * by descending to the visible leaf in BXTopViewController / BXFindNav), not
 * from the system gesture stacking. Leaving it enabled keeps native swipes
 * working in every app. One physical swipe is still guaranteed to be one level
 * by BXTransitionInFlight() (bail while iOS is already transitioning) and by
 * the mutual-exclusion delegate below. */

/* ---------------- locate the nav that actually owns the visible page ---------------- */
/*
 * The v10 approach (descend from window.rootViewController) was unreliable:
 * Settings has an OUTER UINavigationController whose stack is
 * [PSUIPrefsListController, PSUIPrefsRootController], and PSUIPrefsRootController
 * is ITSELF a UINavigationController (stack 2-3). Whichever one BXTopViewController
 * stopped at decided which stack got popped, so the same swipe sometimes popped
 * the inner stack (correct, one level) and sometimes the outer stack (removed the
 * whole inner nav = "three levels at once").
 *
 * v11 fixes this by starting from the finger: hit-test the touch point, walk the
 * responder chain up to the UIViewController actually under the finger, then pick
 * the INNERMOST navigation controller whose stack contains that VC. That nav is
 * unambiguously the one showing the page the user is looking at, so popping it is
 * always exactly one level.
 */
static UIViewController *BXViewControllerAtPoint(UIView *root, CGPoint pInWindow,
                                                 UIView *refWindow) {
    if (!root || !refWindow) return nil;
    if (root.hidden || root.alpha < 0.01) return nil;
    CGPoint local = [root convertPoint:pInWindow fromView:refWindow];
    if (!CGRectContainsPoint(root.bounds, local)) return nil;
    /* deepest subview first */
    NSArray *subs = [root subviews];
    for (UIView *sub in subs) {
        UIViewController *vc = BXViewControllerAtPoint(sub, pInWindow, refWindow);
        if (vc) return vc;
    }
    /* this view's own next responder may be a view controller */
    UIResponder *r = [root nextResponder];
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = [r nextResponder];
    }
    return nil;
}

static void BXCollectNavs(id vc, NSMutableArray *out, NSInteger depth) {
    if (!vc || depth > 24) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        if (![out containsObject:vc]) [out addObject:vc];
    }
    if (![vc isKindOfClass:[UIViewController class]]) return;
    UIViewController *uivc = (UIViewController *)vc;
    for (UIViewController *child in [uivc childViewControllers]) {
        BXCollectNavs(child, out, depth + 1);
    }
    id presented = [uivc presentedViewController];
    if (presented) BXCollectNavs(presented, out, depth + 1);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *stackVC in [(UINavigationController *)vc viewControllers]) {
            BXCollectNavs(stackVC, out, depth + 1);
        }
    }
}

/* Pick the nav that DIRECTLY owns the finger's VC. "Innermost" must NOT be
 * guessed from stack depth: in Settings the outer nav has stack=2 while the
 * inner PSUIPrefsRootController has stack=3, so "smallest stack" picks the
 * wrong (outer) one. The correct nav is simply vc.navigationController - the
 * controller that pushed the very page under the finger. */
static UINavigationController *BXNavForViewController(UIViewController *vc) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) return nil;

    /* 1) the VC's own navigation controller is unambiguously the owner */
    if ([vc respondsToSelector:@selector(navigationController)]) {
        UINavigationController *nav = [vc navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXLog(@"nav-for-vc owner: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
    }

    /* 2) the VC may itself be a nav (e.g. finger landed on an embedded nav) */
    if ([vc isKindOfClass:[UINavigationController class]] &&
        [(UINavigationController *)vc viewControllers].count > 1) {
        BXLog(@"nav-for-vc self: %@ stack=%lu", NSStringFromClass([vc class]),
              (unsigned long)[(UINavigationController *)vc viewControllers].count);
        return (UINavigationController *)vc;
    }

    /* 3) walk parents up: first ancestor with a poppable nav wins */
    UIViewController *cur = [vc parentViewController];
    NSInteger guard = 0;
    while (cur && guard++ < 32) {
        UINavigationController *nav = [cur navigationController];
        if ([nav isKindOfClass:[UINavigationController class]] && nav.viewControllers.count > 1) {
            BXLog(@"nav-for-vc parent: %@ stack=%lu vc=%@", NSStringFromClass([nav class]),
                  (unsigned long)[nav viewControllers].count, NSStringFromClass([vc class]));
            return nav;
        }
        if ([cur isKindOfClass:[UINavigationController class]] &&
            [(UINavigationController *)cur viewControllers].count > 1) {
            BXLog(@"nav-for-vc parentNav: %@ stack=%lu vc=%@", NSStringFromClass([cur class]),
                  (unsigned long)[(UINavigationController *)cur viewControllers].count,
                  NSStringFromClass([vc class]));
            return (UINavigationController *)cur;
        }
        cur = [cur parentViewController];
    }

    /* 4) last resort: collect all navs and take the deepest poppable one */
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *navs = [NSMutableArray array];
    for (UIWindow *w in [app windows]) BXCollectNavs([w rootViewController], navs, 0);
    UINavigationController *best = nil;
    for (UINavigationController *nav in navs) {
        if (nav.viewControllers.count > 1 &&
            (!best || nav.viewControllers.count > best.viewControllers.count)) best = nav;
    }
    if (best) BXLog(@"nav-for-vc fallback: %@ stack=%lu vc=%@", NSStringFromClass([best class]),
                    (unsigned long)[best viewControllers].count, NSStringFromClass([vc class]));
    return best;
}

/*
 * The stock UINavigationController back gesture is a
 * UIScreenEdgePanGestureRecognizer exposed as interactivePopGestureRecognizer.
 * If it and our pan both consume one physical swipe, iOS pops one level and BX
 * pops another -> the "returns two levels" seen in Settings. Recognize these
 * as the one system gesture that must never run together with ours.
 */
static BOOL BXIsSystemBackGesture(UIGestureRecognizer *other) {
    if (!other) return NO;
    if ([other isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) return YES;
    @try {
        id top = BXTopViewController();
        UINavigationController *nav = BXFindNav(top, 0);
        if (nav && other == [nav interactivePopGestureRecognizer]) return YES;
    } @catch (NSException *e) {
        /* ignore */
    }
    return NO;
}

/*
 * v19: apps such as Xiaohongshu ship their OWN full-screen global back pan
 * (not the stock UIScreenEdgePanGestureRecognizer). Our global pan lives on
 * the window and recognizes on the same touch, so the app pops one level and
 * we pop another -> the two gestures fight and pages jump two levels / feel
 * stuck. When such an app gesture is active along the finger's responder
 * chain, yield to it: the app performs its native back and we do nothing.
 * Direction check keeps ordinary horizontal drags/tab pans from triggering a
 * false yield.
 */
static CFAbsoluteTime sAppNativePanAt = 0;

static BOOL BXAppNativeBackPanActive(UIPanGestureRecognizer *ours, UIView *view) {
    /* v20: in Messages the app's rightward cell gesture is "pin/edit", not a
     * back - never mistake it for an app-native back or we yield and lose the
     * swipe entirely. Our back wins there instead (see delegate below). */
    if (BXIsMessagesApp()) return NO;

    UIView *v = view;
    int depth = 0;
    while (v && depth++ < 24) {
        NSArray *gs = [v gestureRecognizers] ?: @[];
        for (UIGestureRecognizer *g in gs) {
            if (g == ours) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;   /* one of ours on the window */
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            if (BXIsSystemBackGesture(g)) continue;                  /* stock pop handled elsewhere */
            UIGestureRecognizerState s = [g state];
            if (s != UIGestureRecognizerStateBegan && s != UIGestureRecognizerStateChanged) continue;
            if ([v isKindOfClass:[UIScrollView class]] &&
                g == [(UIScrollView *)v panGestureRecognizer]) continue;  /* list scroll */
            UIPanGestureRecognizer *pg = (UIPanGestureRecognizer *)g;
            CGPoint tr = [pg translationInView:v];
            if (tr.x > 10.0 && tr.x >= fabs(tr.y) * 0.8) {
                BXLog(@"yield: app native back pan %@ state=%ld tx=%.1f on %@",
                      NSStringFromClass([g class]), (long)s, tr.x, NSStringFromClass([v class]));
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

static UIView *BXHitViewAtPoint(UIView *root, CGPoint pInRoot) {
    if (!root) return nil;
    @try {
        return [root hitTest:pInRoot withEvent:nil];
    } @catch (NSException *e) {
        return nil;
    }
}

/*
 * v20: keyboard / input accessory views own their own touch gestures. The
 * delete key in third-party keyboards (e.g. WeChat Input) supports press-and-
 * slide-up for "delete all". Our window-level pan used to begin whenever the
 * touch started inside the right-edge band (the delete key sits bottom-right),
 * and cancelsTouchesInView=YES then cancelled the key's touch -> slide-up died.
 * Detect the keyboard/input chain from the touch view and leave those touches
 * entirely to the keyboard. This applies to BOTH edge and global modes.
 */
static BOOL BXIsKeyboardInputChain(UIView *v) {
    int depth = 0;
    while (v && depth++ < 16) {
        NSString *cn = NSStringFromClass([v class]);
        if ([cn rangeOfString:@"Keyboard" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cn rangeOfString:@"InputView" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cn rangeOfString:@"InputAccessory" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cn rangeOfString:@"TextEffects" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [v isKindOfClass:[UITextField class]] || [v isKindOfClass:[UITextView class]]) {
            return YES;
        }
        v = [v superview];
    }
    return NO;
}

/* v20: Messages handles a left-to-right swipe on a message cell as its own
 * "pin/edit" action and steals the gesture from us. The user wants a swipe to
 * go back instead. Recognise Messages so we can (a) never yield to its cell
 * pan and (b) require its gestures to fail behind ours. */
static BOOL BXIsMessagesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"com.apple.MobileSMS"] ||
              [bid isEqualToString:@"com.apple.mobilesms"];
    });
    return yes;
}

/*
 * One gesture = exactly one level back, matching a real home-indicator tap:
 *   pop one nav level -> dismiss one presented VC -> webview back one page
 *   -> already at root: go home.
 * No delayed "did the page move?" probe: that probe mis-reads the in-flight
 * pop animation and fires a second back, which is what skipped levels.
 */
static void BXPerformBack(BOOL isGlobal) {
    if (BXTransitionInFlight()) {
        BXLog(@"back: skip, system transition already in flight");
        return;
    }

    /* NOTE: the system interactive pop is now suppressed in
     * gestureRecognizerShouldBegin: (as soon as our global pan starts), not
     * here. Suppressing it after the gesture ended was too late: the system
     * had already claimed the swipe and popped its own level. */

    UIWindow *window = BXKeyWindow();

    /* Which page was under the finger when the gesture began? */
    id hitVC = objc_getAssociatedObject(sCurrentPan, &kBXHitVCKey);
    if (!hitVC || [hitVC isKindOfClass:[NSNull class]]) hitVC = BXTopViewController();

    UINavigationController *nav = BXNavForViewController(hitVC);
    if (nav && nav.viewControllers.count > 1) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        /* v18: no animated pop. iOS's own pop animation blocks touches for its
         * full duration and made the first -> second back feel stuck. The stack
         * change is instant; the short fade layer animation is purely visual. */
        BXQuickBackAnimation(nav.view, kCATransitionFade, nil);
        [nav popViewControllerAnimated:NO];
        BXLog(@"back: nav pop one level (quick fade) -> %@",
              NSStringFromClass([[nav topViewController] class]));
        return;
    }

    id top = BXTopViewController();
    if ([top isKindOfClass:[UIViewController class]] && [top presentingViewController]) {
        sOurPopAt = CFAbsoluteTimeGetCurrent();
        UIViewController *uivc = (UIViewController *)top;
        UIView *container = uivc.view.superview ?: uivc.view;
        BXQuickBackAnimation(container, kCATransitionFade, nil);
        [uivc dismissViewControllerAnimated:NO completion:nil];
        BXLog(@"back: dismiss one presented VC (quick fade)");
        return;
    }

    if (BXWKWebGoBack(window, 0)) {
        BXLog(@"back: webview go back one page");
        return;
    }

    /*
     * At the top level. Only the right-edge (edge) gesture goes home, matching
     * the tweak's original "go home from top level" promise. The global
     * left->right gesture deliberately stops here: in the field it overlapped
     * the system pop and produced two levels in one swipe (e.g. closing a
     * comment sheet AND returning to the desktop).
     */
    if (!isGlobal) {
        UIApplication *app = [UIApplication sharedApplication];
        SEL suspendSel = NSSelectorFromString(@"suspend");
        if (app && [app respondsToSelector:suspendSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [app performSelector:suspendSel];
#pragma clang diagnostic pop
            BXLog(@"back: at root, go home");
        } else {
            BXLog(@"back: at root, no home selector available");
        }
    } else {
        BXLog(@"back: at root, global stop (no go-home)");
    }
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

                /* v20: never begin on the keyboard/input accessory. Otherwise
                 * cancelsTouchesInView eats the key's own press-and-slide
                 * gestures (WeChat Input delete-all). */
                UIView *kbHit = BXHitViewAtPoint(view, p);
                if (BXIsKeyboardInputChain(kbHit)) {
                    BXLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([kbHit class]));
                    return NO;
                }

                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* New physical gesture: clear the "already decided" flag so
                 * this swipe can fire again. */
                objc_setAssociatedObject(g, &kBXConsumedKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* Record the exact VC under the finger. This is the page the
                 * user is actually looking at; the nav owning it is the one we
                 * must pop (never guess from window.rootViewController). */
                UIViewController *hitVC = BXViewControllerAtPoint(view, p, view);
                objc_setAssociatedObject(g, &kBXHitVCKey, hitVC ?: [NSNull null],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);

                /* Remember the list under the start point and its offset, so
                 * at the end we can tell a real scroll from a back swipe. */
                UIScrollView *sv = BXScrollViewUnderPoint(view, p, view, 0);
                if (sv) {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, sv,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey,
                                             [NSValue valueWithCGPoint:[sv contentOffset]],
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    objc_setAssociatedObject(g, &kBXScrollViewKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    objc_setAssociatedObject(g, &kBXStartOffsetKey, nil,
                                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }

                BOOL ok = YES;
                if (mode == kBXModeEdge) {
                    CGFloat band = MIN(kBXEdgeBand, width * 0.4);
                    ok = (p.x >= width - band);
                    if (BXDebugLog()) BXLog(@"shouldBegin edge x=%.1f width=%.1f band=%.1f ok=%d",
                                            p.x, width, band, ok);
                } else {
                    BXLog(@"shouldBegin global x=%.1f y=%.1f", p.x, p.y);
                }
                return ok;
            } @catch (NSException *e) {
                BXLog(@"shouldBegin exception: %@", e);
                return NO;
            }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        /* Stay simultaneous with scroll views so we still receive pans that
         * begin on a list - BXHandlePan's direction filter then rejects the
         * vertical scroll. But never run together with the stock back gesture:
         * that is exactly what produced two levels in one swipe. */
        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            @try {
                if (BXIsSystemBackGesture(o)) return NO;
                /* v21 Messages fix: v20 returned NO here, which let the cell's
                 * own pin/edit recognizer win and fail our pan entirely. Allow
                 * simultaneous recognition, then disable that recognizer for a
                 * moment so only our back swipe acts. Cover ALL recognizer
                 * classes (swipe/private pan), not just UIPanGestureRecognizer,
                 * and never touch the scroll view's own pan. */
                if (BXIsMessagesApp()) {
                    UIView *ov = [o view];
                    BOOL isScrollPan = NO;
                    if ([o isKindOfClass:[UIPanGestureRecognizer class]] &&
                        [ov isKindOfClass:[UIScrollView class]]) {
                        isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                    }
                    if (!isScrollPan) {
                        UIGestureRecognizerState os = [o state];
                        if (os == UIGestureRecognizerStateBegan || os == UIGestureRecognizerStateChanged) {
                            BXLog(@"messages: suppress gesture %@ state=%ld",
                                  NSStringFromClass([o class]), (long)os);
                            [o setEnabled:NO];
                            UIGestureRecognizer *weakO = o;
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                                           dispatch_get_main_queue(), ^{
                                [weakO setEnabled:YES];
                            });
                        }
                    }
                    return YES;
                }
            } @catch (NSException *e) {
                /* ignore */
            }
            return YES;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");

        /* No failure dependency in either direction. Declaring both
         * "require failure of" and "be required to fail by" for the same
         * system gesture is a circular dependency that UIKit resolves
         * arbitrarily. Mutual exclusion in shouldRecognizeSimultaneously +
         * disabling the stock pop at shouldBegin is deterministic. */
        IMP reqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRequireFailureOfGestureRecognizer:),
                        reqIMP, "B@:@@");

        IMP beReqIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return NO;
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldBeRequiredToFailByGestureRecognizer:),
                        beReqIMP, "B@:@@");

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
    /* Fire as soon as the finger travels far enough (Changed), so the page
     * starts returning while the finger is still moving - like the system's
     * interactive pop, which tracks the finger instead of waiting for lift-off.
     * Ended stays as a fallback for slow swipes that never reach the threshold
     * until release. One physical gesture = at most one back (kBXConsumedKey). */
    UIGestureRecognizerState st = pan.state;
    if (st != UIGestureRecognizerStateChanged && st != UIGestureRecognizerStateEnded) return;

    /* Already made a decision for this gesture (fired a back or skipped a
     * scroll) - ignore every later Changed/Ended callback from the same swipe. */
    if (objc_getAssociatedObject(pan, &kBXConsumedKey)) return;

    sCurrentPan = pan;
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

    /* Direction must be horizontal. v22: GLOBAL mode accepts BOTH directions.
     * The field log showed real back attempts in cracked apps / Messages being
     * thrown away here (ignore ... tx=-229) because global only allowed a
     * left-to-right swipe. Edge mode stays right-edge -> left, as before.
     * List scrolling is still rejected by the same-axis contentOffset check
     * below, so accepting either horizontal direction does not make lists
     * fire a back. */
    BOOL horizontal = (fabs(t.y) <= fabs(t.x) * kBXDirectionRatio + 8.0);
    BOOL dirOK = isGlobal ? (fabs(t.x) >= kBXTriggerDistance * 0.55)
                          : (t.x <= -kBXTriggerDistance * 0.55);
    BOOL enough;
    if (st == UIGestureRecognizerStateChanged) {
        enough = dirOK && (fabs(t.x) >= kBXChangedTriggerDist);
    } else {
        BOOL fastEnough = isGlobal ? (fabs(v.x) >= kBXVelocityGate) : (v.x <= -kBXVelocityGate);
        enough = dirOK && (fabs(t.x) >= kBXTriggerDistance || fastEnough);
    }

    if (!isGlobal && startValue) {
        CGFloat band = MIN(kBXEdgeBand, CGRectGetWidth(view.bounds) * 0.4);
        if (start.x < CGRectGetWidth(view.bounds) - band) enough = NO;
    }

    /* A real back swipe on a list leaves contentOffset alone; an actual scroll
     * moves it. If the list under the finger scrolled, this gesture is a scroll
     * - consume it so neither this Changed nor the later Ended fires a back. */
    if (isGlobal) {
        UIScrollView *sv = objc_getAssociatedObject(pan, &kBXScrollViewKey);
        NSValue *startOffValue = objc_getAssociatedObject(pan, &kBXStartOffsetKey);
        if (sv && startOffValue) {
            CGPoint nowOff = [sv contentOffset];
            CGPoint startOff = [startOffValue CGPointValue];
            CGFloat offX = fabs(nowOff.x - startOff.x);
            CGFloat offY = fabs(nowOff.y - startOff.y);
            CGFloat moved = offX + offY;
            CGFloat panX = fabs(t.x), panY = fabs(t.y);
            BOOL panHorizontal = (panX >= panY);
            /* v21: a real horizontal back swipe often makes a nested list
             * bounce a few pixels. Only treat it as a scroll when the content
             * offset moved along the SAME axis as the finger and moved a
             * meaningful fraction of the finger travel. This was swallowing
             * global back in apps with nested scroll views (cracked IPAs
             * included) because any >6px offset was called a scroll. */
            BOOL offMatchesPan = panHorizontal ? (offX > offY * 1.5) : (offY > offX * 1.5);
            if (moved > 8.0 && offMatchesPan && moved > MAX(panX, panY) * 0.30) {
                BXLog(@"skip: list scrolled moved=%.1f offX=%.1f offY=%.1f panX=%.1f panY=%.1f",
                      moved, offX, offY, panX, panY);
                objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return;
            }
        }
    }

    if (!horizontal || !enough) {
        /* Not there yet on Changed: leave the gesture unconsumed so a later
         * Changed (or Ended) can still fire. v16: log every rejected Ended
         * unconditionally - a dropped quick swipe was invisible before because
         * this line sat behind the debug switch, which hid the actual cause. */
        if (st == UIGestureRecognizerStateEnded) {
            BXLog(@"ignore mode=%ld st=ended h=%d e=%d start=%.1f tx=%.1f ty=%.1f vx=%.1f vy=%.1f",
                  (long)mode, horizontal, enough, start.x, t.x, t.y, v.x, v.y);
        }
        return;
    }

    /* v19: when the app is already handling the swipe with its own global
     * back pan (Xiaohongshu, etc.), let it own the gesture. Firing ours too
     * produced two levels / a stuck feel. Consume this swipe so neither this
     * Changed nor the following Ended adds a second back. The short window
     * also covers the case where the app's pan ends a moment before ours is
     * evaluated. Edge mode is untouched (no app gesture there). */
    if (isGlobal) {
        UIView *hit = BXHitViewAtPoint(view, start);
        BOOL appActive = BXAppNativeBackPanActive(pan, hit ?: view);
        CFAbsoluteTime now0 = CFAbsoluteTimeGetCurrent();
        if (!appActive && sAppNativePanAt > 0 && now0 - sAppNativePanAt < 0.20) {
            appActive = YES;
            BXLog(@"yield: app native back pan just ended dt=%.2f", now0 - sAppNativePanAt);
        }
        if (appActive) {
            sAppNativePanAt = now0;
            objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    /* v24: the other pan (edge/global) must not turn this same physical swipe
     * into a second back. A short window is enough (both pans react within
     * ~0.05s of one physical swipe); 0.60s was too long and swallowed genuine
     * quick follow-up swipes. */
    if (sLastFirePan && pan != sLastFirePan && now - sLastFire < 0.30) {
        BXLog(@"dual-pan ignore other pan dt=%.2f mode=%ld", now - sLastFire, (long)mode);
        objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (now - sLastFire < kBXBackCooldown) {
        BXLog(@"cooldown ignore dt=%.2f", now - sLastFire);
        return;
    }
    sLastFire = now;
    sLastFirePan = pan;

    /* Decide once: mark consumed before performing so no later callback of
     * this same gesture can add a second level. */
    objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BXLog(@"recognize mode=%@ dir=%@ state=%@ tx=%.1f ty=%.1f vx=%.1f vy=%.1f startX=%.1f",
          isGlobal ? @"global" : @"edge",
          t.x >= 0 ? @"right" : @"left",
          st == UIGestureRecognizerStateChanged ? @"changed" : @"ended",
          t.x, t.y, v.x, v.y, start.x);

    /* v20: removed BXHaptic call - haptic feedback belongs to the deleted
     * home-indicator feature; gesture back itself is unaffected. */

    /* Do the real one-level back directly (BXRouter +routeTap needs a tapID
     * context and was proven a no-op in the field). */
    BXLog(@"perform one-step back mode=%@", isGlobal ? @"global" : @"edge");
    BXPerformBack(isGlobal);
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
        /* Cancel the underlying view's touches as soon as this pan recognizes.
         * With NO, a swipe that starts on a button/cell let the button also
         * receive touchesEnded -> it fired (e.g. opening the choicy plugin page)
         * at the same time our back gesture popped a level. YES means the
         * button gets touchesCancelled instead, so a swipe only goes back.
         * A plain tap has no movement -> the pan never leaves Possible and the
         * button still works; list scrolling is driven by the scroll view's
         * OWN recognizer, which is unaffected by this flag. */
        [pan setCancelsTouchesInView:YES];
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
        /* See edge pan: YES stops a swipe starting on a button/cell from also
         * tapping that button. Plain taps and scroll-view scrolling unaffected. */
        [pan setCancelsTouchesInView:YES];
        [pan setDelaysTouchesBegan:NO];
        [pan setDelaysTouchesEnded:NO];
        objc_setAssociatedObject(pan, &kBXPanKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(pan, &kBXModeKey, @(kBXModeGlobal), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [window addGestureRecognizer:pan];
    }

    objc_setAssociatedObject(window, &kBXInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BXLog(@"installed pans on window %@ edge=%d global=%d cancelsTouches=1",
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
        BXLog(@"init v24.0.0 bundle=%@", bid ?: @"?");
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

        /* v21: install the manual Bundle ID editor inside Preferences. The
         * preference bundle registers BottomxAppListController lazily, so poll
         * briefly until the class exists instead of hooking at dylib load. */
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            if (!BXInstallSettingsHook()) {
                __block NSInteger tries = 0;
                sSettingsTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                                  repeats:YES
                                                                    block:^(NSTimer *timer) {
                    if (BXInstallSettingsHook() || ++tries >= 240) {
                        [timer invalidate];
                        sSettingsTimer = nil;
                    }
                }];
            }
        }

        for (NSNumber *delay in @[@0.2, @1.0, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                BXSweepWindows();
            });
        }
    }
}
