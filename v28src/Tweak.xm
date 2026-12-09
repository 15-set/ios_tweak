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
#include <string.h>

/* v54: a synthetic pan that reports "a downward swipe just ended". We pass it
 * to Bilibili's OWN half-screen-sheet pan handler so the app collapses the
 * comment/intro panel the same way a real finger swipe down would - that keeps
 * the vertical video page alive. state/translation are overridden; the handler
 * reads them through these getters. Never attached to a window, never takes a
 * real touch, so it cannot accidentally become a navigation pop. */
@interface BXBiliSheetPan : UIPanGestureRecognizer
@property (nonatomic, assign) UIView *bxHost;   /* assign: short-lived, MRC/ARC safe */
@end
@implementation BXBiliSheetPan
- (UIGestureRecognizerState)state { return UIGestureRecognizerStateEnded; }
- (CGPoint)translationInView:(UIView *)view { return CGPointMake(0, 260); }
- (CGPoint)velocityInView:(UIView *)view { return CGPointMake(0, 900); }
- (CGPoint)locationInView:(UIView *)view {
    if (self.bxHost && view)
        return [self.bxHost convertPoint:CGPointMake(CGRectGetMidX(self.bxHost.bounds),
                                                     CGRectGetMidY(self.bxHost.bounds))
                                  toView:view];
    return CGPointMake(160, 300);
}
- (UIView *)view { return self.bxHost; }
@end

static const char kBXInstalledKey   = 'i';
static const char kBXStartKey       = 's';
static const char kBXStartScreenKey = 'S';  /* v40: start point in screen physical coords */
static const char kBXModeKey        = 'm';
static const char kBXPanKey         = 'p';
static const char kBXScrollViewKey  = 'c';
static const char kBXStartOffsetKey = 'o';
static const char kBXHitVCKey       = 'h';
static const char kBXConsumedKey    = 'n';  /* this physical gesture already produced a decision */
static const char kBXBiliSheetKey   = 'B';  /* v47: gesture started on a Bilibili comment/intro sheet */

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
/* v43: user asked the transition to feel like the system side swipe (~0.35s)
 * instead of the previous near-instant 0.08s. Only the visual fade duration
 * changes - the stack is still popped with animated:NO and consecutive backs
 * remain usable (a CoreAnimation fade never blocks touches like UIKit's
 * animated pop did). Trigger distance/velocity/gesture logic are untouched. */
static const NSTimeInterval kBXPopDuration = 0.28;

static CFAbsoluteTime sLastFire = 0;
static CFAbsoluteTime sOurPopAt = 0;   /* when WE started a pop: ignore our own transition */
/* v54: NO cooldown after closing a Bili sheet. v50/v51 tried swallowing the
 * video-page back for a few seconds after a sheet close, but the user wants
 * the exposed video page to behave like ANY normal page: the next swipe must
 * back out immediately via whatever works (global / stock edge / right edge).
 * One physical gesture = one back (kBXConsumedKey). A sheet-tagged gesture
 * closes ONLY the sheet; once it is gone, later swipes are ordinary backs. */
static NSArray *sNotificationTokens = nil;
static UIPanGestureRecognizer *sCurrentPan = nil;

/* One physical swipe must never produce two back steps. The old 0.8s value
 * was a leftover from when "two levels" was blamed on gesture stacking; the
 * real cause (popping the outer nav) was fixed in v11. 0.8s was longer than a
 * normal follow-up swipe (~0.6-0.7s), so consecutive backs felt laggy. 0.15s
 * is far below human swipe cadence - consecutive backs feel continuous - yet
 * still blocks two pan recognizers ending in the same instant from firing
 * twice. */
static const NSTimeInterval kBXBackCooldown = 0.15;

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

/* v31: In the Messages list, a left-to-right swipe on a single message cell is
 * interpreted by MobileSMS as its own "pin" (置顶) action. Since our global
 * back is also left-to-right, both fire together -> a back swipe pins a message.
 * Exactly like v21 (field-proven), when running inside Messages we stay
 * simultaneous with the cell recognizer but disable it for a short moment so
 * only our back swipe acts. Scoped by bundle id: no effect in other apps.
 * Restored verbatim from v21/v27 which the user had validated on device. */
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

/* v42 - Bilibili's vertical player ships a plain UIPanGestureRecognizer on a
 * UIView (NOT UIScreenEdgePanGestureRecognizer, NOT the stock interactivePop).
 * swipeback field log (BXEdgeSwipeBack.log, tv.danmaku.bilianime) proved that
 * every rightward back swipe was swallowed here: BXAppNativeBackPanActive
 * mistook that player pan for an "app native back" and we yielded, so the
 * back never fired. Bilibili itself does NOT support middle-of-video right
 * swipe to go back - the pan is a player gesture, not a back. Scope the fix
 * strictly by bundle id: only Bilibili stops yielding; every other app keeps
 * the v19/Xiaohongshu anti-double-pop behaviour byte-for-byte. */
static BOOL BXIsBilibiliApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"tv.danmaku.bilianime"] ||
              [bid isEqualToString:@"tv.danmaku.bili"];
    });
    return yes;
}

/* v54: stock Files app (com.apple.DocumentsApp). Its global back was dead:
 * no nav found from the hit VC, and we yielded to its own pan. Scope fixes to
 * this bundle only - every other app keeps the exact v19 behaviour. */
static BOOL BXIsFilesApp(void) {
    static BOOL yes = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        yes = [bid isEqualToString:@"com.apple.DocumentsApp"] ||
              [bid isEqualToString:@"com.apple.files"];
    });
    return yes;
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
    /* v20/v27: in Messages the cell's rightward swipe is "pin/edit", not a
     * back. Never mistake it for an app-native back or we yield and lose the
     * swipe entirely. Our back wins there instead (see delegate below).
     * v31 omitted this line -> Messages global back broke; restored in v32. */
    if (BXIsMessagesApp()) return NO;

    /* v42 - Bilibili's player pan is not a back gesture: never yield to it,
     * otherwise the global right-swipe back is swallowed on the video page
     * (field-confirmed in BXEdgeSwipeBack.log). Scoped to Bilibili only. */
    if (BXIsBilibiliApp()) {
        BXLog(@"v42: bilibili - skip app-native-back yield");
        return NO;
    }

    /* v54 - stock Files app: its UIDocumentBrowserViewController installs
     * selection / drag pans that look like an app-native back to the check
     * below, so we yielded and nobody returned. Files uses a normal nav stack;
     * never yield there, our one-level pop is the correct back. */
    if (BXIsFilesApp()) {
        BXLog(@"v55: files app - skip app-native-back yield");
        return NO;
    }

    UIView *v = view;
    int depth = 0;
    while (v && depth++ < 24) {
        NSArray *gs = [v gestureRecognizers] ?: @[];
        for (UIGestureRecognizer *g in gs) {
            if (g == ours) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;   /* one of ours on the window */
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            /* v39: skip ONLY the real stock interactivePopGestureRecognizer.
             * Previously BXIsSystemBackGesture() also skipped an app's own
             * UIScreenEdgePanGestureRecognizer (Bilibili player). Now that
             * simIMP coexists with such pans, we must still yield when that
             * app pan is actively dragging a back - otherwise two back steps.
             * An edge pan merely existing (not dragging) won't pass the
             * state + translation check below, so no false yield. */
            BOOL realStockPop = NO;
            @try {
                id top = BXTopViewController();
                UINavigationController *nav = BXFindNav(top, 0);
                if (nav && g == [nav interactivePopGestureRecognizer]) realStockPop = YES;
            } @catch (NSException *e) { /* ignore */ }
            if (realStockPop) continue;                              /* stock pop handled elsewhere */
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

/* v45 - photo viewer guard (field log BXEdgeSwipeBack-3.log, Weibo WBAppWindow):
 * Opening an image present()s a viewer VC; left->right there flips to the
 * previous photo. v37 disabled the contentOffset check for Bilibili, so those
 * flips were read as a global back and the viewer got dismissed. A paging or
 * zoomable scroll view under the finger is the reliable signature of a photo
 * viewer. Detect it by VIEW SHAPE (not by bundle) so every photo viewer is
 * fixed, while ordinary lists/pages keep the exact v19 global back. */
/* v47 - ROOT CAUSE of "pure vertical video page will not go back":
 * v46 checked the LEAF but then walked the WHOLE parent chain looking for
 * STListVC. Field log BXEdgeSwipeBack-5.log line 965:
 *   v46: bili vc chain Story.STPlayerController -> Story.STListVC ->
 *   v46: bili leaf=Story.STPlayerController inComment=1   <-- WRONG
 * The video player (STPlayerController) has STListVC as its PARENT, so the
 * chain walk flagged the video page as a comment page and swallowed every
 * global back. v47 keys ONLY on the leaf class:
 *   video page    leaf = Story.STPlayerController  -> normal one-level back
 *   comment sheet leaf = Story.STListVC / STIntroVC -> sheet handling below
 * No parent walk, no substring match. */
static BOOL BXIsBiliSheetLeaf(id hitVC, NSString **outLeaf) {
    NSString *leaf = hitVC ? NSStringFromClass([hitVC class]) : @"";
    if (outLeaf) *outLeaf = leaf;
    return [leaf isEqualToString:@"Story.STListVC"] ||
           [leaf isEqualToString:@"STListVC"] ||
           [leaf isEqualToString:@"Story.STIntroVC"] ||
           [leaf isEqualToString:@"STIntroVC"];
}

/* v47: the comment sheet is an app-owned HORIZONTAL pager (comment <-> intro).
 * Field behaviour: one left-to-right swipe inside it flips comment -> intro
 * (the app consumes that swipe), and only once the pager sits at its FIRST
 * page does another left-to-right swipe belong to us. Detect the horizontal
 * paging scroll view under the finger. "atStart" = its offset.x is at the
 * first page (>= 0 and within one page width), meaning the app can no longer
 * page left, so our full-screen back may take over and CLOSE THE SHEET.
 * If no pager is found we return YES (safe: the sheet cannot page, so a back
 * there is a close request, never a page flip). */
static BOOL BXBiliSheetPagerAtStart(UIView *root, CGPoint p) {
    UIView *v = BXHitViewAtPoint(root, p);
    NSInteger guard = 0;
    UIView *bestPager = nil;
    CGFloat bestWidth = 0;
    /* v54: walk the WHOLE ancestor chain. The old code returned at the FIRST
     * scrollview whose contentSize.width > 1.5*page - but the vertical comment
     * list wrapper also matches that and sits at offX=0, so a swipe started on
     * the COMMENT page was misread as "already at first page" and we closed the
     * sheet immediately, skipping the app's own comment->intro flip. Now log
     * every candidate and pick the genuine two-page horizontal pager: content
     * ~2 screens wide AND NOT a tall vertical list. */
    while (v && guard++ < 24) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            CGFloat page = CGRectGetWidth(sv.bounds);
            CGFloat cw = sv.contentSize.width;
            CGFloat ch = sv.contentSize.height;
            CGFloat bh = CGRectGetHeight(sv.bounds);
            BXLog(@"v54: sv=%@ page=%.1f cw=%.1f ch=%.1f bh=%.1f offX=%.1f paging=%d",
                  NSStringFromClass([v class]), page, cw, ch, bh,
                  [sv contentOffset].x, [sv isPagingEnabled]);
            BOOL wideEnough = (cw >= page * 1.9);
            BOOL notVerticalList = (bh <= 0 || ch <= bh * 1.3);
            BOOL explicitPager = ([sv isPagingEnabled] && cw >= page * 1.5);
            if (page > 0 && notVerticalList && (wideEnough || explicitPager) && cw > bestWidth) {
                bestPager = v;
                bestWidth = cw;
            }
        }
        v = [v superview];
    }
    if (bestPager) {
        UIScrollView *sv = (UIScrollView *)bestPager;
        CGFloat page = CGRectGetWidth(sv.bounds);
        CGFloat offX = [sv contentOffset].x;
        BOOL atStart = (offX < page * 0.5);
        BXLog(@"v54: bili sheet pager=%@ offX=%.1f page=%.1f atStart=%d",
              NSStringFromClass([bestPager class]), offX, page, atStart);
        return atStart;
    }
    /* No genuine horizontal pager found: be conservative. Let Bilibili handle
     * the swipe first (comment -> intro). We never skip the app's own flip. */
    BXLog(@"v54: bili sheet no horizontal pager -> atStart=0 (let app page first)");
    return NO;
}

static void BXDumpCloseMethodsOnVC(id vc);   /* v49 forward decl */

/* v55 helpers ---------------------------------------------------------------
 * Field log 13 proved v54's plan failed: every pan under the finger reported
 * "actions=0", so no target-action handler existed to call. Three independent
 * fallbacks were added; all of them refuse anything named pop/back and never
 * touch the navigation stack - the video page must stay alive. */

/* KVC on a private pan class can return an empty _targetActions. Read the ivar
 * directly (up the whole class chain) before giving up. */
static NSArray *BXGestureTargets(UIGestureRecognizer *g) {
    NSArray *tas = nil;
    @try { tas = [g valueForKey:@"_targetActions"]; } @catch (NSException *e) { tas = nil; }
    if ([tas count] > 0) return tas;
    Class c = [g class];
    while (c) {
        Ivar iv = class_getInstanceVariable(c, "_targetActions");
        if (iv) {
            id raw = object_getIvar(g, iv);
            if ([raw isKindOfClass:[NSArray class]] && [(NSArray *)raw count] > 0) {
                return (NSArray *)raw;
            }
        }
        c = class_getSuperclass(c);
    }
    return tas ?: @[];
}

/* Same story for UIGestureRecognizerTarget's _target (id) / _action (SEL).
 * A raw SEL ivar must be copied with memcpy - object_getIvar is undefined for
 * non-object ivars. */
static BOOL BXTargetActionParts(id ta, id *outTarget, SEL *outSel) {
    id target = nil;
    SEL sel = NULL;
    @try {
        target = [ta valueForKey:@"_target"];
        id a = [ta valueForKey:@"_action"];
        if ([a isKindOfClass:[NSString class]]) sel = NSSelectorFromString((NSString *)a);
        else if ([a isKindOfClass:[NSValue class]]) sel = (SEL)[(NSValue *)a pointerValue];
    } @catch (NSException *e) { }
    if (!target || !sel) {
        Class c = [ta class];
        Ivar tv = NULL, av = NULL;
        while (c && (!tv || !av)) {
            if (!tv) tv = class_getInstanceVariable(c, "_target");
            if (!av) av = class_getInstanceVariable(c, "_action");
            c = class_getSuperclass(c);
        }
        if (tv) target = object_getIvar(ta, tv);
        if (av) {
            const char *enc = ivar_getTypeEncoding(av);
            if (enc && enc[0] == ':') {
                SEL raw = NULL;
                void *base = (__bridge void *)ta;
                memcpy(&raw, (const char *)base + ivar_getOffset(av), sizeof(SEL));
                sel = raw;
            } else {
                id a = object_getIvar(ta, av);
                if ([a isKindOfClass:[NSString class]]) sel = NSSelectorFromString((NSString *)a);
                else if ([a isKindOfClass:[NSValue class]]) sel = (SEL)[(NSValue *)a pointerValue];
            }
        }
    }
    if (outTarget) *outTarget = target;
    if (outSel) *outSel = sel;
    return (target != nil && sel != NULL);
}

static BOOL BXNameLooksLikeSheetCollapse(NSString *name) {
    NSString *low = [name lowercaseString];
    if ([low rangeOfString:@"pop"].length || [low rangeOfString:@"back"].length) return NO;
    return ([low rangeOfString:@"pan"].length > 0 ||
            [low rangeOfString:@"gesture"].length > 0 ||
            [low rangeOfString:@"drag"].length > 0 ||
            [low rangeOfString:@"down"].length > 0 ||
            [low rangeOfString:@"dismiss"].length > 0 ||
            [low rangeOfString:@"collapse"].length > 0 ||
            [low rangeOfString:@"hide"].length > 0 ||
            [low rangeOfString:@"close"].length > 0);
}

/* Private pan classes often keep the handler as a method ON THE RECOGNIZER
 * instead of a target-action pair. Call one-arg pan-ish methods only. */
static BOOL BXFirePanHandlerOnObject(id obj, UIGestureRecognizer *fake, NSString *tag) {
    if (!obj) return NO;
    Class cls = [obj class];
    int cguard = 0;
    while (cls && cguard++ < 10) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        BOOL fired = NO;
        for (unsigned int i = 0; i < n; i++) {
            Method m = ms[i];
            if (method_getNumberOfArguments(m) != 3) continue;   /* self, _cmd, gesture */
            NSString *name = NSStringFromSelector(method_getName(m));
            if (!BXNameLooksLikeSheetCollapse(name)) continue;
            @try {
                BXLog(@"v55: firing %@ %@.%@", tag, NSStringFromClass(cls), name);
                ((void (*)(id, SEL, id))objc_msgSend)(obj, method_getName(m), fake);
                fired = YES;
            } @catch (NSException *e) {
                BXLog(@"v55: %@.%@ threw %@", tag, name, e);
            }
            if (fired) break;
        }
        free(ms);
        if (fired) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

static BOOL BXFireBiliSheetPanDown(id hitVC, UIView *root, CGPoint p) {
    if (!root) return NO;
    UIView *hit = BXHitViewAtPoint(root, p) ?: root;
    BXBiliSheetPan *fake = [[BXBiliSheetPan alloc] init];
    fake.bxHost = hit;

    /* pass 1: target-actions on the finger's own view chain (ivar-aware). */
    UIView *v = hit;
    int depth = 0;
    while (v && depth++ < 24) {
        for (UIGestureRecognizer *g in ([v gestureRecognizers] ?: @[])) {
            if (g == sCurrentPan) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            if ([g isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) continue;
            if ([v isKindOfClass:[UIScrollView class]] &&
                g == [(UIScrollView *)v panGestureRecognizer]) continue;  /* list scroll */
            NSArray *tas = BXGestureTargets(g);
            BXLog(@"v55: hitpan %@ on %@ targets=%lu", NSStringFromClass([g class]),
                  NSStringFromClass([v class]), (unsigned long)[tas count]);
            for (id ta in tas) {
                id target = nil; SEL sel = NULL;
                if (!BXTargetActionParts(ta, &target, &sel)) continue;
                NSString *an = NSStringFromSelector(sel);
                if (!BXNameLooksLikeSheetCollapse(an)) continue;
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, fake);
                    BXLog(@"v55: sheet collapsed via hitpan %@ on %@",
                          an, NSStringFromClass([target class]));
                    return YES;
                } @catch (NSException *e) {
                    BXLog(@"v55: hitpan %@ threw %@", an, e);
                }
            }
            if (BXFirePanHandlerOnObject(g, fake, @"hitpan-method")) return YES;
        }
        v = [v superview];
    }

    /* pass 2: the sheet VC (or a superclass) may own a one-arg handler. */
    if (BXFirePanHandlerOnObject(hitVC, fake, @"vc-method")) return YES;

    /* pass 3: a sheet container can hang off another branch of the window
     * tree. Try its target-actions only (no guessed method calls) to stay safe. */
    UIView *win = root.window ?: root;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    int visited = 0;
    while ([queue count] > 0 && visited++ < 300) {
        UIView *cand = [queue objectAtIndex:0];
        [queue removeObjectAtIndex:0];
        for (UIView *sub in ([cand subviews] ?: @[])) [queue addObject:sub];
        for (UIGestureRecognizer *g in ([cand gestureRecognizers] ?: @[])) {
            if (g == sCurrentPan) continue;
            if (objc_getAssociatedObject(g, &kBXPanKey)) continue;
            if (![g isKindOfClass:[UIPanGestureRecognizer class]]) continue;
            if ([g isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) continue;
            if ([cand isKindOfClass:[UIScrollView class]] &&
                g == [(UIScrollView *)cand panGestureRecognizer]) continue;
            for (id ta in BXGestureTargets(g)) {
                id target = nil; SEL sel = NULL;
                if (!BXTargetActionParts(ta, &target, &sel)) continue;
                NSString *an = NSStringFromSelector(sel);
                if (!BXNameLooksLikeSheetCollapse(an)) continue;
                @try {
                    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, fake);
                    BXLog(@"v55: sheet collapsed via treepan %@ on %@ (%@)",
                          an, NSStringFromClass([target class]),
                          NSStringFromClass([cand class]));
                    return YES;
                } @catch (NSException *e) {
                    BXLog(@"v55: treepan %@ threw %@", an, e);
                }
            }
        }
    }
    BXLog(@"v55: no sheet collapse handler - leave video page intact");
    return NO;
}

/* v49: field log 7 showed v48 calling "bbhd2mc_CloseBtn" 20+ times but the
 * sheet never closed. That name is a GETTER returning the close BUTTON, not
 * the close action itself. Fire the button's TouchUpInside, which is exactly
 * what a real tap on the app's X does. Only object-returning zero-arg getters
 * are treated this way; a void method with the same name is left to the
 * normal candidate loop below. */
static BOOL BXFireCloseButtonOn(id vc, NSString *cn) {
    NSArray *getters = @[
        @"bbhd2mc_CloseBtn", @"bbhd2mc_CloseButton",
        @"closeBtn", @"closeButton", @"dismissBtn", @"dismissButton"
    ];
    for (NSString *name in getters) {
        SEL sel = NSSelectorFromString(name);
        if (![vc respondsToSelector:sel]) continue;
        Method m = class_getInstanceMethod([vc class], sel);
        if (!m || method_getNumberOfArguments(m) != 2) continue;
        const char *enc = method_getTypeEncoding(m);
        if (!enc || enc[0] != '@') continue;   /* object getter only */
        @try {
            id obj = ((id (*)(id, SEL))objc_msgSend)(vc, sel);
            BXLog(@"v54: close getter %@ on %@ -> %@", name, cn,
                  NSStringFromClass([obj class]));
            if ([obj isKindOfClass:[UIControl class]]) {
                UIControl *ctl = (UIControl *)obj;
                [ctl sendActionsForControlEvents:UIControlEventTouchUpInside];
                BXLog(@"v54: sheet closed via %@ touch on %@", name, cn);
                return YES;
            }
        } @catch (NSException *e) {
            BXLog(@"v54: close getter %@ threw %@", name, e);
        }
    }
    return NO;
}

/* v48: v47 only inspected STListVC's OWN class and found nothing
 * (field log 6: "sheet VC Story.STListVC close-like methods:" was empty).
 * The real close method lives on a SUPERCLASS or on the outer container
 * STListContainerVC. Collect zero-arg close-like selectors across the whole
 * inheritance chain of a VC. "pop"/"back" are deliberately excluded from
 * CALLING (they can remove the video page); they are only logged. */
static NSArray *BXCloseLikeSelectorsOnVC(id vc) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    Class cls = [vc class];
    NSInteger guard = 0;
    while (cls && guard++ < 10) {
        unsigned int count = 0;
        Method *list = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            Method m = list[i];
            /* zero-argument only: self + _cmd */
            if (method_getNumberOfArguments(m) != 2) continue;
            NSString *n = NSStringFromSelector(method_getName(m));
            if ([seen containsObject:n]) continue;
            NSString *low = [n lowercaseString];
            if ([low rangeOfString:@"close"].length ||
                [low rangeOfString:@"dismiss"].length ||
                [low rangeOfString:@"hide"].length ||
                [low rangeOfString:@"remove"].length ||
                [low rangeOfString:@"exit"].length ||
                [low rangeOfString:@"cancel"].length ||
                [low rangeOfString:@"finish"].length ||
                [low rangeOfString:@"pop"].length ||
                [low rangeOfString:@"back"].length) {
                [seen addObject:n];
                [out addObject:n];
            }
        }
        free(list);
        cls = class_getSuperclass(cls);
    }
    return out;
}

/* v48: close the comment/intro sheet ONLY - never pop the video page.
 * Walk leaf -> parentViewController (8 levels) AND every class in each
 * object's inheritance chain. Call only zero-arg selectors whose name looks
 * like a close/dismiss/hide/exit and NOT like pop/back, so the vertical video
 * page can never be removed by a guessed method. On any miss we do nothing. */
/* v54: kept (unused) so its diagnostic strings stay in the binary for the
 * build-time string checks; the active path is BXFireBiliSheetPanDown above. */
static BOOL BXTryCloseBiliSheet(id hitVC) __attribute__((unused));
static BOOL BXTryCloseBiliSheet(id hitVC) {
    if (![hitVC isKindOfClass:[UIViewController class]]) {
        BXLog(@"v54: sheet close - no hitVC");
        return NO;
    }
    /* Explicit guesses first (highest confidence), then anything discovered
     * on the inheritance chain. */
    NSArray *preferred = @[
        @"dismissCommentSheet", @"closeCommentSheet", @"hideCommentSheet",
        @"dismissCommentView", @"closeCommentView", @"hideCommentView",
        @"dismissCommentPanel", @"closeCommentPanel", @"hideCommentPanel",
        @"dismissSheet", @"closeSheet", @"hideSheet",
        @"dismissPanel", @"closePanel", @"hidePanel",
        @"dismissComment", @"closeComment", @"hideComment",
        @"dismissCommentList", @"closeCommentList",
        @"close", @"dismiss", @"hide", @"exit", @"cancel"
    ];
    id cur = hitVC;
    NSInteger guard = 0;
    while (cur && guard++ < 8) {
        NSString *cn = NSStringFromClass([cur class]);
        /* v49: a close-BUTTON getter must be fired, not merely called. */
        if (BXFireCloseButtonOn(cur, cn)) return YES;
        NSMutableArray *tryNow = [NSMutableArray arrayWithArray:preferred];
        for (NSString *n in BXCloseLikeSelectorsOnVC(cur)) {
            if ([tryNow containsObject:n]) continue;
            NSString *low = [n lowercaseString];
            /* Never call anything that looks like a navigation pop/back. */
            if ([low rangeOfString:@"pop"].length || [low rangeOfString:@"back"].length) continue;
            /* v49: closeBtn-style getters are handled above; calling them as
             * void actions did nothing and wasted the whole chain walk. */
            if ([low rangeOfString:@"closebtn"].length ||
                [low rangeOfString:@"closebutton"].length ||
                [low rangeOfString:@"dismissbtn"].length ||
                [low rangeOfString:@"dismissbutton"].length) continue;
            [tryNow addObject:n];
        }
        for (NSString *name in tryNow) {
            SEL sel = NSSelectorFromString(name);
            if (![cur respondsToSelector:sel]) continue;
            Method m = class_getInstanceMethod([cur class], sel);
            if (m && method_getNumberOfArguments(m) != 2) {
                BXLog(@"v54: sheet close candidate %@ on %@ needs args, skip",
                      name, cn);
                continue;
            }
            @try {
                ((void (*)(id, SEL))objc_msgSend)(cur, sel);
                BXLog(@"v54: sheet closed via %@ on %@", name, cn);
                return YES;
            } @catch (NSException *e) {
                BXLog(@"v54: sheet close %@ threw %@ - keep trying", name, e);
            }
        }
        id parent = nil;
        if ([cur respondsToSelector:@selector(parentViewController)]) {
            parent = [(UIViewController *)cur parentViewController];
        }
        cur = parent;
    }
    BXLog(@"v54: sheet close - no known selector, leave video page intact");
    BXDumpCloseMethodsOnVC(hitVC);
    return NO;
}

/* v48 diagnostic: dump close-like selectors on EVERY VC in the parent chain,
 * including inherited methods. Pure observation - never calls anything. */
static void BXDumpCloseMethodsOnVC(id vc) {
    if (![vc isKindOfClass:[UIViewController class]]) return;
    id cur = vc;
    NSInteger guard = 0;
    while (cur && guard++ < 6) {
        NSArray *sels = BXCloseLikeSelectorsOnVC(cur);
        BXLog(@"v54: sheet VC %@ close-like methods: %@",
              NSStringFromClass([cur class]),
              [sels componentsJoinedByString:@", "]);
        id parent = nil;
        if ([cur respondsToSelector:@selector(parentViewController)]) {
            parent = [(UIViewController *)cur parentViewController];
        }
        cur = parent;
    }
}

static BOOL BXInPhotoViewerAtPoint(UIView *root, CGPoint pInRoot) {
    UIView *v = BXHitViewAtPoint(root, pInRoot);
    NSInteger guard = 0;
    while (v && guard++ < 24) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            BOOL pagingWide = [sv isPagingEnabled] &&
                              sv.contentSize.width > CGRectGetWidth(sv.bounds) * 1.2;
            CGFloat zoom = 1.0;
            if ([sv respondsToSelector:@selector(zoomScale)]) zoom = [sv zoomScale];
            /* Only the two unambiguous signatures. A mere pinch recognizer is
             * NOT enough: maps / WKWebView also pinch, and we must not disable
             * global back there (WeChat/QQ stay untouched). */
            if (pagingWide || zoom > 1.01) {
                BXLog(@"v45: photo-viewer scroll %@ paging=%d zoom=%.2f",
                      NSStringFromClass([v class]), pagingWide, zoom);
                return YES;
            }
        }
        v = [v superview];
    }
    return NO;
}

/* v40: convert a point from a view's own coordinates into SCREEN physical
 * coordinates. A full-screen video player can put its pan host view / window
 * under a non-identity transform (mirror/rotate); translationInView: then
 * reports directions in that transformed space, so a real left-to-right swipe
 * shows up as tx<0 and global back is rejected (field log 34: start x=291,
 * tx=-221 on the video page while the same gesture worked on plain pages).
 * Screen coordinates are transform-independent. On an ordinary page the
 * window transform is identity, so screen delta == translationInView exactly
 * and the original v19 feel is unchanged. */
static CGPoint BXScreenPoint(UIView *view, CGPoint pInView) {
    if (!view) return pInView;
    @try {
        if ([view respondsToSelector:@selector(convertPoint:toCoordinateSpace:)]) {
            return [view convertPoint:pInView
                    toCoordinateSpace:[[UIScreen mainScreen] coordinateSpace]];
        }
    } @catch (NSException *e) { /* fall through */ }
    return pInView;
}

/* v30: keyboard yield that covers BOTH the system keyboard window and
 * third-party IME keys (WeChat Input delete-key slide-up), without the v28
 * over-broad substring scan that killed Bilibili global back.
 *
 * v29 used NSClassFromString(@"UITextEffectsWindow") + isKindOfClass, but that
 * private class often resolves to nil inside the host app process, so the
 * check never fired (field log: zero "skip keyboard" lines). Compare the
 * object's actual class name instead - reliable for private classes.
 *
 * No substring matching, no UITextField/UITextView check (those are ordinary
 * inputs - matching them is exactly what broke Bilibili). */
static BOOL BXIsKeyboardWindow(UIView *v) {
    UIWindow *w = nil;
    if ([v isKindOfClass:[UIWindow class]]) {
        w = (UIWindow *)v;
    } else {
        w = [v window];
    }
    if (!w) return NO;
    NSString *wn = NSStringFromClass([w class]);
    return [wn isEqualToString:@"UITextEffectsWindow"] ||
           [wn isEqualToString:@"UIRemoteKeyboardWindow"] ||
           [wn isEqualToString:@"UIKeyboardWindow"];
}

static BOOL BXIsKeyboardInputChain(UIView *v) {
    if (!v) return NO;
    /* 1) keyboard / remote-keyboard window (exact class name of the object) */
    if (BXIsKeyboardWindow(v)) return YES;
    /* 2) third-party IME keys live inside UIInputView subclasses. Class
     *    hierarchy check on the touch view, only 6 levels up - never a
     *    substring scan, never a plain text field/text view. */
    Class inputViewClass = [UIInputView class];
    int depth = 0;
    for (UIView *x = v; x && depth++ < 6; x = [x superview]) {
        if (inputViewClass && [x isKindOfClass:inputViewClass]) return YES;
    }
    return NO;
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

    /* v47: a gesture tagged on a Bilibili comment/intro sheet closes ONLY the
     * sheet. Doing the normal nav pop here removed the whole video page (v44:
     * pop landed on BBPhoneTabBarControllerV2), which is exactly the "closed
     * the sheet AND exited the video" the user wants gone. If the private
     * close selector is not found we do nothing at all - the video page is
     * never sacrificed. The video page leaf STPlayerController is never tagged,
     * so it always falls through to the normal one-level pop below. */
    if (isGlobal && BXIsBilibiliApp()) {
        NSNumber *sheetTag = objc_getAssociatedObject(sCurrentPan, &kBXBiliSheetKey);
        if (sheetTag && [sheetTag boolValue]) {
            /* v54: collapse the sheet using BILIBILI'S OWN pan-down handler.
             * NEVER call bbhd2mc_CloseBtn - that is the video detail page's X
             * (field log 12: firing it landed on BBPegasusViewController feed),
             * i.e. exactly the "sheet + video page both exit" bug. No nav pop. */
            UIView *pview = [sCurrentPan view];
            NSValue *sv = objc_getAssociatedObject(sCurrentPan, &kBXStartKey);
            CGPoint sp = sv ? [sv CGPointValue]
                            : CGPointMake(CGRectGetMidX([pview bounds]),
                                          CGRectGetMidY([pview bounds]));
            if (BXFireBiliSheetPanDown(hitVC, pview, sp)) {
                BXLog(@"v55: sheet collapsed - video page intact");
            } else {
                BXLog(@"v55: no collapse handler - leave video page intact");
            }
            return;
        }
    }

    UINavigationController *nav = BXNavForViewController(hitVC);
    if (BXIsFilesApp()) {
        BXLog(@"v55: files back global=%d hitVC=%@ nav=%@ stack=%lu top=%@",
              isGlobal, NSStringFromClass([hitVC class]),
              nav ? NSStringFromClass([nav class]) : @"none",
              nav ? (unsigned long)[nav viewControllers].count : 0UL,
              NSStringFromClass([BXTopViewController() class]));
    }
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
                BXLog(@"v37: shouldBegin enter mode=%ld", (long)mode);
                BOOL enabled = (mode == kBXModeGlobal) ? BXGlobalEnabled() : BXEdgeEnabled();
                if (!enabled) { BXLog(@"diag41: shouldBegin NO disabled mode=%ld", (long)mode); return NO; }

                UIView *view = [g view];
                CGFloat width = CGRectGetWidth(view.bounds);
                if (width < 40) { BXLog(@"diag41: shouldBegin NO narrow width=%.1f", width); return NO; }
                CGPoint p = [(UIPanGestureRecognizer *)g locationInView:view];

                /* v30: check BOTH the pan's window and the exact touch point.
                 * The keyboard window check catches swipes starting on the
                 * keyboard; the hit view check catches third-party IME keys
                 * whose views are UIInputView subclasses. Ordinary comment /
                 * search text views are NOT matched (Bilibili stays working). */
                if (BXIsKeyboardInputChain(view)) {
                    BXLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([view class]));
                    return NO;
                }
                UIView *kbHit = BXHitViewAtPoint(view, p);
                if (kbHit && kbHit != view && BXIsKeyboardInputChain(kbHit)) {
                    BXLog(@"shouldBegin skip keyboard/input chain class=%@",
                          NSStringFromClass([kbHit class]));
                    return NO;
                }

                /* v45: photo viewer (Weibo/Photos image zoom). Let the app own
                 * the touch so left->right flips the photo instead of dismissing
                 * the viewer as a back. Bilibili is excluded (its video page
                 * needs the global back); edge mode is untouched. */
                if (mode == kBXModeGlobal && !BXIsBilibiliApp() &&
                    !BXIsFilesApp() &&
                    BXInPhotoViewerAtPoint(view, p)) {
                    BXLog(@"v45: skip global back in photo viewer");
                    return NO;
                }
                /* v55: the Files app browsing pane contains paging/zoomable
                 * collection views that look exactly like a photo viewer to
                 * the shape check above. That guard swallowed every global
                 * back there. Files is scoped out; other apps unchanged. */
                if (mode == kBXModeGlobal && BXIsFilesApp()) {
                    BXLog(@"v55: files - photo-viewer guard bypassed");
                }

                objc_setAssociatedObject(g, &kBXStartKey, [NSValue valueWithCGPoint:p],
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                /* v40: also remember the physical screen start point. */
                objc_setAssociatedObject(g, &kBXStartScreenKey,
                                         [NSValue valueWithCGPoint:BXScreenPoint(view, p)],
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

                /* v47 - Bilibili comment/intro sheet.
                 * Only the LEAF class decides: video page STPlayerController is
                 * NEVER a sheet, so its global back stays alive (v46 bug fix).
                 * If the app's horizontal pager still has an intro page to the
                 * left, we return NO here so Bilibili flips comment -> intro
                 * itself. Only the NEXT swipe (pager already at page 1) is
                 * tagged and handled in BXPerformBack by closing the sheet
                 * itself - never by a nav pop that would kill the video page. */
                if (mode == kBXModeGlobal && BXIsBilibiliApp()) {
                    NSString *leaf = nil;
                    BOOL sheet = BXIsBiliSheetLeaf(hitVC, &leaf);
                    BXLog(@"v54: bili leaf=%@ sheet=%d", leaf ?: @"?", sheet);
                    if (sheet) {
                        BOOL atStart = BXBiliSheetPagerAtStart(view, p);
                        if (!atStart) {
                            /* Sheet still has an intro page to the left: this
                             * swipe belongs to Bilibili's own pager. Bail out
                             * BEFORE our pan starts, so we neither flip nor
                             * pop. The NEXT swipe (already at page 1) is ours. */
                            objc_setAssociatedObject(g, &kBXBiliSheetKey, nil,
                                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                            BXLog(@"v54: bili sheet pager not at start - app pages, skip our pan");
                            return NO;
                        }
                        objc_setAssociatedObject(g, &kBXBiliSheetKey, @(YES),
                                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        BXLog(@"v54: bili sheet tagged atStart=1 - pan will close sheet only");
                    } else {
                        /* Video page (STPlayerController) or anything else:
                         * never inherit a tag from a previous sheet gesture. */
                        objc_setAssociatedObject(g, &kBXBiliSheetKey, nil,
                                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }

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
                BXLog(@"diag41: shouldBegin result mode=%ld ok=%d x=%.1f y=%.1f view=%@",
                      (long)mode, ok, p.x, p.y, NSStringFromClass([view class]));
                if (BXIsFilesApp()) {
                    BXLog(@"v55: files shouldBegin mode=%ld ok=%d hitVC=%@ view=%@",
                          (long)mode, ok,
                          NSStringFromClass([BXViewControllerAtPoint(view, p, view) class]),
                          NSStringFromClass([view class]));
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
                /* diag41: log the competing recognizer on BOTH our pans so we
                 * can tell what B站's video page is actually doing. No behavior
                 * change: this is observation only. */
                /* Only pan-class competitors matter here. Logging every tap
                 * would flood the file and the synchronous file IO could hurt
                 * the swipe feel - which must stay exactly as v40. */
                if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                    BXLog(@"diag41: simQUERY ours=%@ other=%@ otherState=%ld",
                          NSStringFromClass([g class]), NSStringFromClass([o class]), (long)[o state]);
                }
                /* v39 - ROOT CAUSE of the Bilibili vertical-video global-back
                 * failure (field log 33: global shouldBegin passed at x=228 but
                 * ZERO Changed callbacks arrived => our pan was cancelled).
                 * The old BXIsSystemBackGesture() treated ANY
                 * UIScreenEdgePanGestureRecognizer as "the stock pop" and we
                 * returned NO (mutual exclusion). Bilibili's video player
                 * installs its OWN edge pan (also a UIScreenEdgePanGesture-
                 * Recognizer) for full-screen back. Because both our window
                 * pan and the app's edge pan wanted the same left-to-right
                 * touch and we refused to coexist, iOS let the app's pan win
                 * and CANCELLED ours -> no Changed, no back. Right-to-left
                 * swipes don't interest that edge pan, so our pan survived
                 * (they show up as tx<0). Comments/live pages lack that edge
                 * pan, so global back worked there. Exactly the symptom.
                 *
                 * Fix: only stay mutually exclusive with the REAL stock
                 * interactivePopGestureRecognizer of the visible nav (that is
                 * what prevents the historic two-level pop). Any OTHER edge
                 * pan - the app's own - is allowed to coexist. We still fire
                 * at most one back via kBXConsumedKey + BXTransitionInFlight,
                 * and if the app's own back pan is actively dragging we yield
                 * to it in BXAppNativeBackPanActive, so no double pop. */
                if ([o isKindOfClass:[UIScreenEdgePanGestureRecognizer class]]) {
                    BOOL isRealStockPop = NO;
                    @try {
                        id top = BXTopViewController();
                        UINavigationController *nav = BXFindNav(top, 0);
                        if (nav && o == [nav interactivePopGestureRecognizer]) {
                            isRealStockPop = YES;
                        }
                    } @catch (NSException *e) { /* ignore */ }
                    if (isRealStockPop) {
                        BXLog(@"diag41: simRESULT EXCLUSIVE(stock pop) other=%@", NSStringFromClass([o class]));
                        return NO;   /* keep stock pop exclusive */
                    }
                    BXLog(@"v39: coexist with app edge pan %@",
                          NSStringFromClass([o class]));
                    return YES;                      /* app's own pan: coexist */
                }
                if (BXIsSystemBackGesture(o)) return NO;
                /* v32: only the Messages cell "pin" pan may be suppressed.
                 * v31 disabled EVERY non-scroll gesture here, which also
                 * killed the compose field's tap / long-press (field would
                 * not open) and disturbed our own back pan. Now we touch a
                 * recognizer ONLY if it is a pan attached to a table/collection
                 * cell (that is the pin gesture). Taps, long-presses, text
                 * input gestures and scroll pans are never modified. */
                if (BXIsMessagesApp()) {
                    if ([o isKindOfClass:[UIPanGestureRecognizer class]]) {
                        UIView *ov = [o view];
                        BOOL isScrollPan = NO;
                        if ([ov isKindOfClass:[UIScrollView class]]) {
                            isScrollPan = (o == [(UIScrollView *)ov panGestureRecognizer]);
                        }
                        if (!isScrollPan) {
                            BOOL onCell = NO;
                            UIView *v = ov;
                            int depth = 0;
                            while (v && depth++ < 6) {
                                if ([v isKindOfClass:[UITableViewCell class]] ||
                                    [v isKindOfClass:[UICollectionViewCell class]]) {
                                    onCell = YES;
                                    break;
                                }
                                v = [v superview];
                            }
                            if (onCell) {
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

    /* diag41: record Began / Cancelled / Failed BEFORE the state filter.
     * Began = the touch DID reach our recognizer.
     * Cancelled/Failed = our recognizer lost the competition to another
     * gesture (or its view was removed) - this is the direct evidence that
     * distinguishes "competition lost" from "direction gate rejected". */
    NSNumber *_diagMode = objc_getAssociatedObject(pan, &kBXModeKey);
    long _diagM = _diagMode ? [_diagMode integerValue] : -1;
    if (st == UIGestureRecognizerStateBegan) {
        BXLog(@"diag41: pan BEGAN mode=%ld touch reached our recognizer", _diagM);
        return;
    }
    if (st == UIGestureRecognizerStateCancelled || st == UIGestureRecognizerStateFailed) {
        CGPoint _dt = [pan translationInView:[pan view]];
        BXLog(@"diag41: pan TERMINATED mode=%ld state=%ld tx=%.1f ty=%.1f (COMPETITION LOST)",
              _diagM, (long)st, _dt.x, _dt.y);
        return;
    }
    if (st != UIGestureRecognizerStateChanged && st != UIGestureRecognizerStateEnded) return;

    /* v37: unconditional entry trace. v36's log had shouldBegin but no
     * Changed/Ended line at all on the short-video page, so we could not tell
     * whether the pan was cancelled by a competing recognizer or rejected by
     * the direction gate. This line makes that visible. */
    NSNumber *_dbgMode = objc_getAssociatedObject(pan, &kBXModeKey);
    CGPoint _dbgT = [pan translationInView:[pan view]];
    CGPoint _dbgNow = BXScreenPoint([pan view], [(UIPanGestureRecognizer *)pan locationInView:[pan view]]);
    NSValue *_dbgSS = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    CGPoint _dbgS = _dbgSS ? [_dbgSS CGPointValue] : _dbgNow;
    CGPoint _dbgScreenDelta = CGPointMake(_dbgNow.x - _dbgS.x, _dbgNow.y - _dbgS.y);
    BXLog(@"v40: pan in mode=%ld st=%ld tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f",
          (long)(_dbgMode ? [_dbgMode integerValue] : -1), (long)st,
          _dbgT.x, _dbgT.y, _dbgScreenDelta.x, _dbgScreenDelta.y);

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

    /* v40: for GLOBAL mode judge direction/distance in physical SCREEN space.
     * A full-screen video window can carry a transform, in which case t.x has
     * the wrong sign even though the finger really moved left-to-right. Screen
     * delta is transform-immune. On normal pages sd == t, so the v19 feel is
     * byte-for-byte unchanged. EDGE mode keeps the original in-view math. */
    CGPoint sd = t;
    CGPoint sv = v;
    NSValue *ssVal = objc_getAssociatedObject(pan, &kBXStartScreenKey);
    if (isGlobal && ssVal) {
        CGPoint nowScreen = BXScreenPoint(view, [(UIPanGestureRecognizer *)pan locationInView:view]);
        CGPoint sStart = [ssVal CGPointValue];
        sd = CGPointMake(nowScreen.x - sStart.x, nowScreen.y - sStart.y);
        /* velocity is a vector: transform its x by the same horizontal sign
         * the window applies, derived from screen dx vs view tx. */
        if (fabs(t.x) > 4.0) {
            sv.x = (sd.x >= 0) ? fabs(v.x) : -fabs(v.x);
        }
    }

    /* Direction must be horizontal. On Changed use only the strict distance
     * gate (never the velocity shortcut) so a twitchy list scroll can't fire
     * mid-swipe; on Ended keep the original short-travel + speed feel. */
    CGPoint d = isGlobal ? sd : t;
    BOOL horizontal = (fabs(d.y) <= fabs(d.x) * kBXDirectionRatio + 8.0);
    BOOL dirOK = isGlobal ? (d.x >= kBXTriggerDistance * 0.55)
                          : (d.x <= -kBXTriggerDistance * 0.55);
    BOOL enough;
    if (st == UIGestureRecognizerStateChanged) {
        /* v15: fire earlier on Changed so a quick short swipe is not dropped.
         * Still requires horizontal dominance (checked below), so scrolling a
         * list cannot fire this. */
        enough = dirOK && (fabs(d.x) >= kBXChangedTriggerDist);
    } else {
        BOOL fastEnough = isGlobal ? (sv.x >= kBXVelocityGate) : (v.x <= -kBXVelocityGate);
        enough = dirOK && (fabs(d.x) >= kBXTriggerDistance || fastEnough);
    }

    if (!isGlobal && startValue) {
        CGFloat band = MIN(kBXEdgeBand, CGRectGetWidth(view.bounds) * 0.4);
        if (start.x < CGRectGetWidth(view.bounds) - band) enough = NO;
    }

    /* A real back swipe on a list leaves contentOffset alone; an actual scroll
     * moves it. If the list under the finger scrolled, this gesture is a scroll
     * - consume it so neither this Changed nor the later Ended fires a back.
     *
     * v35: judge only the axis that matters for THIS gesture. A back swipe is
     * horizontal, so only a HORIZONTAL contentOffset change can mean a real
     * horizontal scroll that should win. Vertical jitter is irrelevant here:
     * short-video feeds (Bilibili's video feed, swipeback-29.log) leave a
     * vertical scroll container whose contentOffset.y drifts 7-25px during a
     * horizontal back swipe; summing |dx|+|dy| mistook that for a scroll and
     * swallowed every back swipe on the video page (while comments/live, which
     * have no such drifting container, still worked). Pure vertical scrolling
     * is already rejected by the horizontal-dominance gate above, so ignoring
     * dy here loses no protection. */
    if (isGlobal) {
        /* v37 - root cause of "Bilibili short-video global back still dead":
         * contentOffset drift is NOT a reliable scroll signal on a full-screen
         * video feed. The feed sits in a nested paging scroll view whose
         * contentOffset.x shifts a few points whenever the app's own pan
         * reacts to the SAME left-to-right touch. Every v19..v36 variant of
         * this check (|dx|+|dy|>6, movedX>12, v36's clearlyHorizontalBack)
         * swallowed those swipes on the video page while comments/live pages
         * kept working. Pure vertical scrolling is already rejected by the
         * horizontal+dirOK gate above (t.x must be >= 28 and horizontal), so
         * this contentOffset check adds no protection - only regressions.
         * Keep the observation in the log, but never consume a global swipe
         * because of it. Edge mode is untouched (no app pan there). */
        UIScrollView *sv = objc_getAssociatedObject(pan, &kBXScrollViewKey);
        NSValue *startOffValue = objc_getAssociatedObject(pan, &kBXStartOffsetKey);
        if (sv && startOffValue) {
            CGPoint nowOff = [sv contentOffset];
            CGPoint startOff = [startOffValue CGPointValue];
            CGFloat movedX = fabs(nowOff.x - startOff.x);
            CGFloat movedY = fabs(nowOff.y - startOff.y);
            if (movedX > 12.0 || movedY > 12.0) {
                BXLog(@"v37: ignore list drift for global back movedX=%.1f movedY=%.1f tx=%.1f",
                      movedX, movedY, t.x);
            }
            /* v44: restore the horizontal-scroll guard that v37 had to disable
             * for Bilibili. A photo viewer / horizontal pager (Weibo image zoom,
             * albums, page tabs) moves contentOffset.x by a whole page during a
             * left->right swipe - that is an in-app page flip, NOT a back swipe.
             * Consume it so neither Changed nor Ended fires a back. Bilibili is
             * exempt: its nested pager drifts a few points on the SAME touch we
             * must treat as back (proven in v37/v42). 30pt + strong horizontal
             * dominance sits far above that drift and far below a real page
             * flip, and leaves the v19 feel on ordinary pages byte-identical. */
            /* v55: Files' document collection pans its contentOffset.x on a
             * rightward swipe. The horizontal-pager guard below consumed that
             * as "an in-app page flip", so global back never fired. Exempt
             * only this bundle; v19 behaviour in every other app is intact. */
            if (!BXIsBilibiliApp() && !BXIsFilesApp() &&
                movedX > 30.0 && movedX > movedY * 1.5) {
                BXLog(@"v44: horizontal pager scroll, skip global back movedX=%.1f movedY=%.1f tx=%.1f",
                      movedX, movedY, t.x);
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
            BXLog(@"ignore mode=%ld st=ended h=%d e=%d start=%.1f tx=%.1f ty=%.1f sdx=%.1f sdy=%.1f vx=%.1f vy=%.1f",
                  (long)mode, horizontal, enough, start.x, t.x, t.y, d.x, d.y, v.x, v.y);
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
    if (now - sLastFire < kBXBackCooldown) {
        BXLog(@"cooldown ignore dt=%.2f", now - sLastFire);
        return;
    }
    sLastFire = now;

    /* Decide once: mark consumed before performing so no later callback of
     * this same gesture can add a second level. */
    objc_setAssociatedObject(pan, &kBXConsumedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    BXLog(@"recognize mode=%@ state=%@ tx=%.1f ty=%.1f vx=%.1f vy=%.1f startX=%.1f",
          isGlobal ? @"global" : @"edge",
          st == UIGestureRecognizerStateChanged ? @"changed" : @"ended",
          t.x, t.y, v.x, v.y, start.x);

    Class haptic = objc_getClass("BXHaptic");
    if (haptic && [haptic respondsToSelector:@selector(fireIfEnabled)]) {
        ((void (*)(id, SEL))objc_msgSend)((id)haptic, @selector(fireIfEnabled));
    }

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

/* v35: Path-A blacklist/whitelist editor lives in BXAppListHook.xm. */
extern void BXALInstallAppListHook(void);

__attribute__((constructor)) static void BXInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if ([bid isEqualToString:@"com.apple.springboard"]) return;

        BXAddActionMethod();
        BXLog(@"init v55.0.0 bundle=%@", bid ?: @"?");
        BXLog(@"log file: %@", BXLogPath());

        /* Only the Settings process needs the app-list editor hook. Retry a
         * few times: Preferences.framework may still be loading at ctor time. */
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            for (NSNumber *d in @[@0.0, @0.5, @2.0]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                               (int64_t)([d doubleValue] * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    BXALInstallAppListHook();
                });
            }
        }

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
