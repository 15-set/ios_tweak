/*
 FullScreenBack v1.0.0 - universal full-screen interactive pop gesture (injection dylib).

 Request: extract WCPulse's "left swipe back" + "full-screen back" into ONE
 self-contained dylib that works in ANY app.

 Why rewrite instead of copying WCPulse bytecode:
   WCPulse implements this against WeChat private classes (WXFullScreenGestureRecognizer,
   MMUINavigationController, setM_bInteractivePopEnabled:) which do not exist in
   other apps. This build uses ONLY public UIKit mechanisms that every app has,
   so the exact same effect works universally. Zero external dependencies
   (no substrate / ellekit / jbroot) => safe for TrollFools-style IPA injection.

 Mechanism (FDFullscreenPopGesture approach, implemented with pure objc runtime):
   1) Hook -[UINavigationController viewDidLoad] with an EXACT v@: signature.
   2) On viewDidLoad, build ONE full-screen UIPanGestureRecognizer bound to the
      system interactive-transition target/action (handleNavigationTransition:),
      added to nav.view. This single gesture covers BOTH edge swipe AND full-screen
      swipe, so "left swipe back" + "full-screen back" are both satisfied.
   3) Disable the system UIScreenEdgePanGestureRecognizer to avoid double-pop.
      If (and only if) we fail to build the full-screen gesture, we leave the
      system edge gesture enabled as a graceful fallback (edge swipe still works).
   4) Custom gesture delegate allows pop only when nav stack > 1 (never pop root)
      and the pan velocity points rightwards. Allows simultaneous recognition so
      scroll views keep working.

 Target resolution (multi-path, iOS 12..17):
   path A: pop.delegate responds to handleNavigationTransition: (older iOS)
   path B: KVC pop._targets -> UITargetedProxy._target (iOS 10+)
   All KVC attempts are individually @try/@catch guarded.

 Crash-safety lessons from prior work:
   - Fixed class + fixed selector + exact signature hook. NEVER iterate
     objc_getClassList and hook unknown signatures in a constructor.
   - Original IMP called with the exact v@: signature.
   - Associated-object guard prevents duplicate installs.
   - Every ObjC call that touches system internals is exception-guarded.

 Log via NSLog only (no file writes): [FSB]
*/

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kFSBInstalled = @"fsb_installed_v1";
static NSString *const kFSBFullPan   = @"fsb_fullpan_v1";
static NSString *const kFSBOwnerNav  = @"fsb_owner_nav_v1";

#pragma mark - gesture delegate (dynamically created class)

static Class FSBDelegateClass(void) {
    static Class cls = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = objc_allocateClassPair([NSObject class], "FSBFGestureDelegate", 0);
        if (!cls) return;
        class_addProtocol(cls, @protocol(UIGestureRecognizerDelegate));

        // - (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g;   "B@:@"
        IMP beginIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g) {
            @try {
                UINavigationController *nav = objc_getAssociatedObject(g, (__bridge const void *)kFSBOwnerNav);
                if (!nav) return NO;
                if ([[nav viewControllers] count] <= 1) return NO; // never pop root
                if ([g isKindOfClass:[UIPanGestureRecognizer class]]) {
                    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:[g view]];
                    if (v.x <= 0) return NO; // only left-to-right
                }
                return YES;
            } @catch (NSException *e) {
                NSLog(@"[FSB] shouldBegin exception: %@", e);
                return NO;
            }
        });
        class_addMethod(cls, @selector(gestureRecognizerShouldBegin:), beginIMP, "B@:@");

        // - (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
        //   shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o;  "B@:@@"
        IMP simIMP = imp_implementationWithBlock(^BOOL(id me, UIGestureRecognizer *g, UIGestureRecognizer *o) {
            return YES; // coexist with scroll views
        });
        class_addMethod(cls,
                        @selector(gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:),
                        simIMP, "B@:@@");

        objc_registerClassPair(cls);
    });
    return cls;
}

static id FSBPanDelegate(void) {
    static id d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = FSBDelegateClass();
        if (c) d = [[c alloc] init];
    });
    return d;
}

#pragma mark - transition target resolution

static id FSBTransitionTarget(UIGestureRecognizer *pop) {
    SEL action = NSSelectorFromString(@"handleNavigationTransition:");

    // path A: delegate
    @try {
        id t = [pop delegate];
        if (t && [t respondsToSelector:action]) return t;
    } @catch (NSException *e) { /* try next */ }

    // path B: _targets -> UITargetedProxy -> _target
    @try {
        id targets = [pop valueForKey:@"_targets"];
        if ([targets isKindOfClass:[NSArray class]]) {
            for (id proxy in (NSArray *)targets) {
                id real = nil;
                @try { real = [proxy valueForKey:@"_target"]; } @catch (NSException *e) {}
                if (!real) { @try { real = [proxy valueForKey:@"target"]; } @catch (NSException *e) {} }
                if (real && [real respondsToSelector:action]) return real;
            }
        }
    } @catch (NSException *e) { /* none */ }

    return nil;
}

#pragma mark - install on a navigation controller

static void FSBInstall(UINavigationController *nav) {
    if (![nav isKindOfClass:[UINavigationController class]]) return;
    NSNumber *done = objc_getAssociatedObject(nav, (__bridge const void *)kFSBInstalled);
    if (done && [done boolValue]) return;

    UIGestureRecognizer *pop = nil;
    @try { pop = [nav interactivePopGestureRecognizer]; }
    @catch (NSException *e) { return; }
    if (!pop) return;

    SEL action = NSSelectorFromString(@"handleNavigationTransition:");
    id target = FSBTransitionTarget(pop);

    BOOL installedFullPan = NO;
    if (target && [target respondsToSelector:action]) {
        id del = FSBPanDelegate();
        @try {
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:target action:action];
            if (del) [pan setDelegate:del];
            objc_setAssociatedObject(pan, (__bridge const void *)kFSBOwnerNav,
                                     nav, OBJC_ASSOCIATION_ASSIGN);
            [[nav view] addGestureRecognizer:pan];
            objc_setAssociatedObject(nav, (__bridge const void *)kFSBFullPan,
                                     pan, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            installedFullPan = YES;
            NSLog(@"[FSB] full-screen pan installed on %@", NSStringFromClass([nav class]));
        } @catch (NSException *e) {
            NSLog(@"[FSB] install pan exception: %@", e);
            installedFullPan = NO;
        }
    } else {
        NSLog(@"[FSB] transition target unavailable");
    }

    if (installedFullPan) {
        // Full-screen pan replaces the edge gesture -> disable it to avoid double-pop.
        @try { [pop setEnabled:NO]; }
        @catch (NSException *e) { NSLog(@"[FSB] disable edge gesture exception: %@", e); }
    } else {
        // Graceful fallback: keep the system edge swipe-back alive.
        @try { [pop setEnabled:YES]; }
        @catch (NSException *e) { /* ignore */ }
        NSLog(@"[FSB] fallback: system edge swipe only");
    }

    objc_setAssociatedObject(nav, (__bridge const void *)kFSBInstalled,
                             @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - hook -[UINavigationController viewDidLoad]  (exact v@:)

static void (*FSBOrigViewDidLoad)(id, SEL) = NULL;

__attribute__((constructor)) static void FSBInit(void) {
    @autoreleasepool {
        NSLog(@"[FSB] init FullScreenBack v1.0.0");
        Class nc = objc_getClass("UINavigationController");
        if (!nc) { NSLog(@"[FSB] UINavigationController not found"); return; }

        SEL sel = @selector(viewDidLoad);
        Method m = class_getInstanceMethod(nc, sel);
        if (!m) { NSLog(@"[FSB] viewDidLoad method not found"); return; }

        IMP orig = method_getImplementation(m);
        if (!orig) { NSLog(@"[FSB] viewDidLoad IMP null"); return; }
        FSBOrigViewDidLoad = (void (*)(id, SEL))orig;

        IMP newImp = imp_implementationWithBlock(^(id self) {
            if (FSBOrigViewDidLoad) FSBOrigViewDidLoad(self, @selector(viewDidLoad));
            @autoreleasepool {
                @try { FSBInstall((UINavigationController *)self); }
                @catch (NSException *e) { NSLog(@"[FSB] viewDidLoad hook exception: %@", e); }
            }
        });
        method_setImplementation(m, newImp);
        NSLog(@"[FSB] viewDidLoad hooked, ready");
    }
}
