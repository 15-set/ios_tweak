#import "LPGestureController.h"
#import "LPSettings.h"
#import "LPBackAction.h"
#import "LPHIDEvent.h"
#import <objc/message.h>
#import <objc/runtime.h>

#pragma mark - Safe dynamicobjc plumbing (private classes are never linked)

static id LPObjectCall(id target, SEL selector) {
    if (!target || !selector || ![target respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, selector);
}

static id LPClassCall(Class cls, SEL selector) {
    if (!cls || !selector || ![cls respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)cls, selector);
}

NSString *LPFrontmostBundleID(void) {
    NSArray<NSString *> *holderNames = @[ @"SBMainWorkspace", @"SBApplicationController", @"SpringBoard" ];
    NSArray<NSString *> *appSelectors = @[ @"frontmostApplication", @"frontmostApplicationIfAny", @"_frontmostApplication" ];
    NSArray<NSString *> *idSelectors = @[ @"bundleIdentifier", @"displayIdentifier", @"applicationBundleIdentifier" ];

    for (NSString *name in holderNames) {
        Class cls = NSClassFromString(name);
        if (!cls) continue;

        id holder = LPClassCall(cls, NSSelectorFromString(@"sharedInstance"));
        if (!holder && [name isEqualToString:@"SpringBoard"]) holder = [UIApplication sharedApplication];
        if (!holder) continue;

        for (NSString *selectorName in appSelectors) {
            id app = LPObjectCall(holder, NSSelectorFromString(selectorName));
            if (!app) continue;
            for (NSString *identifierSelector in idSelectors) {
                id value = LPObjectCall(app, NSSelectorFromString(identifierSelector));
                if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return (NSString *)value;
            }
        }
    }
    return nil;
}

static UIEdgeInsets LPScreenInsets(void) {
    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    return key ? key.safeAreaInsets : UIEdgeInsetsZero;
}

static void LPFeedback(NSInteger strength) {
    UIImpactFeedbackStyle style = UIImpactFeedbackStyleLight;
    if (strength == 1) style = UIImpactFeedbackStyleMedium;
    else if (strength == 2) style = UIImpactFeedbackStyleHeavy;
    UIImpactFeedbackGenerator *generator = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [generator prepare];
    [generator impactOccurred];
}

#pragma mark - LPGestureController

@interface LPGestureController () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIPanGestureRecognizer *pan;
@property (nonatomic, strong) id displayIdentity;
@property (nonatomic, assign) SEL installedAddSelector;
@property (nonatomic, assign) BOOL installed;
@property (nonatomic, assign) BOOL armed;
@end

@implementation LPGestureController

+ (instancetype)shared {
    static LPGestureController *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        _pan.delegate = self;
        _pan.minimumNumberOfTouches = 1;
        _pan.maximumNumberOfTouches = 1;
        // A horizontal grab consumes the touch so the foreground app cannot
        // also treat it as a scroll. A vertical grab fails before Began and
        // therefore never steals anything from UIScrollView.
        _pan.cancelsTouchesInView = YES;
        _pan.delaysTouchesBegan = NO;
        _pan.delaysTouchesEnded = NO;
        _pan.enabled = [LPSettings shared].enabled;
    }
    return self;
}

- (void)install {
    if (self.installed) return;
    [self installAttempt:0];
}

- (void)installAttempt:(NSInteger)attempt {
    if ([self registerWithSystemGestureManager]) {
        self.installed = YES;
        [[LPHIDEventSender shared] startCapturingSenderID];
        return;
    }

    if (attempt < 8) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf installAttempt:attempt + 1];
        });
    } else {
        // Degraded mode: gestures are only seen while SpringBoard itself is
        // frontmost. The system gesture manager is the real cross-process route.
        [self attachToSpringBoardWindow];
        self.installed = YES;
        [[LPHIDEventSender shared] startCapturingSenderID];
        NSLog(@"[LeftPanSB] _UISystemGestureManager unavailable; window fallback installed");
    }
}

- (BOOL)registerWithSystemGestureManager {
    Class managerClass = NSClassFromString(@"_UISystemGestureManager");
    if (!managerClass) return NO;

    id manager = LPClassCall(managerClass, NSSelectorFromString(@"sharedInstance"));
    if (!manager) return NO;

    SEL addWithIdentity = NSSelectorFromString(@"addGestureRecognizer:toDisplayWithIdentity:");
    SEL addWithDisplay = NSSelectorFromString(@"addGestureRecognizer:toDisplay:");

    UIScreen *screen = [UIScreen mainScreen];
    id configuration = LPObjectCall(screen, NSSelectorFromString(@"displayConfiguration"));
    id identity = LPObjectCall(configuration, NSSelectorFromString(@"identity"));

    if (identity && [manager respondsToSelector:addWithIdentity]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(manager, addWithIdentity, self.pan, identity);
        self.displayIdentity = identity;
        self.installedAddSelector = addWithIdentity;
        return YES;
    }

    id display = LPObjectCall(screen, NSSelectorFromString(@"_display"));
    if (display && [manager respondsToSelector:addWithDisplay]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(manager, addWithDisplay, self.pan, display);
        self.installedAddSelector = addWithDisplay;
        return YES;
    }
    return NO;
}

- (void)attachToSpringBoardWindow {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if ([NSStringFromClass([window class]) rangeOfString:@"SystemGesture"].location != NSNotFound) {
            [window addGestureRecognizer:self.pan];
            return;
        }
    }
    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    if (key) [key addGestureRecognizer:self.pan];
}

- (void)applySettings {
    LPSettings *settings = [LPSettings shared];
    [settings reload];
    self.pan.enabled = settings.enabled;
}

#pragma mark UIGestureRecognizerDelegate - edge hit test

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != self.pan) return YES;

    LPSettings *settings = [LPSettings shared];
    if (!settings.enabled) return NO;

    NSString *bundleID = LPFrontmostBundleID();
    // Home screen and lock screen have no navigation stack to pop.
    if (!bundleID.length || [settings isExcluded:bundleID]) return NO;

    CGPoint point = [touch locationInView:nil];
    CGRect bounds = [UIScreen mainScreen].bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = CGRectGetHeight(bounds);
    if (point.x < width - settings.edgeWidth) return NO;

    // Keep Control Center (top right) and the Home bar (bottom) to the OS.
    UIEdgeInsets insets = LPScreenInsets();
    CGFloat topGuard = MAX(insets.top + 16.0, 44.0);
    CGFloat bottomGuard = MAX(insets.bottom + 16.0, 48.0);
    if (point.y < topGuard || point.y > height - bottomGuard) return NO;

    return YES;
}

#pragma mark UIGestureRecognizerDelegate - direction lock

// This is the scroll-view fix. UIPanGestureRecognizer asks its delegate right
// before transitioning Possible -> Began; at that moment translation and
// velocity are already available. Returning NO fails the recognizer without
// consuming the touch, so the foreground app's UIScrollView keeps the gesture.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer != self.pan) return YES;

    LPSettings *settings = [LPSettings shared];
    CGPoint translation = [self.pan translationInView:nil];
    CGPoint velocity = [self.pan velocityInView:nil];
    CGFloat absX = fabs(translation.x);
    CGFloat absY = fabs(translation.y);
    CGFloat ratio = settings.directionRatio;

    if (translation.x >= -4.0) return NO;               // must travel left
    if (absX < absY * ratio) return NO;                 // vertical wins
    if (fabs(velocity.x) < fabs(velocity.y) * ratio * 0.5) return NO;
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

#pragma mark Gesture handling

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    LPSettings *settings = [LPSettings shared];
    if (!settings.enabled) {
        self.armed = NO;
        return;
    }

    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            self.armed = YES;
            break;

        case UIGestureRecognizerStateChanged: {
            if (!self.armed) break;
            CGPoint translation = [pan translationInView:nil];
            // Direction can change mid-stroke. Abort early so a scroll that
            // starts diagonal is released back to the app immediately.
            if (fabs(translation.y) > fabs(translation.x) * settings.directionRatio &&
                fabs(translation.y) > 12.0) {
                self.armed = NO;
                pan.enabled = NO;
                pan.enabled = YES;
            }
            break;
        }

        case UIGestureRecognizerStateEnded: {
            if (!self.armed) break;
            self.armed = NO;

            CGPoint translation = [pan translationInView:nil];
            CGPoint velocity = [pan velocityInView:nil];
            CGFloat travelled = -translation.x;
            BOOL distanceOK = travelled >= settings.threshold;
            BOOL flickOK = (-velocity.x >= settings.flickVelocity) &&
                           (travelled >= settings.threshold * 0.35);
            if (distanceOK || flickOK) [self fireBackAction];
            break;
        }

        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            self.armed = NO;
            break;

        default:
            break;
    }
}

- (void)fireBackAction {
    LPSettings *settings = [LPSettings shared];
    NSString *bundleID = LPFrontmostBundleID();
    LPBackKind kind = [settings backKindForBundleID:bundleID];
    CGSize size = [UIScreen mainScreen].bounds.size;

    NSArray<LPHIDStep *> *sequence = [LPBackAction sequenceForKind:kind
                                                       screenSize:size
                                                         settings:settings];
    if (!sequence.count) return;

    [[LPHIDEventSender shared] postSequence:sequence];

    if (settings.hapticEnabled) LPFeedback(settings.hapticStrength);
}

@end
