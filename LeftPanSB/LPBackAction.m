#import "LPBackAction.h"
#import <UIKit/UIKit.h>

@implementation LPBackAction

+ (CGFloat)topBarY {
    UIWindow *key = [UIApplication sharedApplication].keyWindow;
    CGFloat top = key ? key.safeAreaInsets.top : 20.0;
    return MAX(44.0, top + 22.0);
}

+ (NSArray<LPHIDStep *> *)tapAtX:(CGFloat)x y:(CGFloat)y {
    LPHIDStep *down = [LPHIDStep stepWithX:x y:y phase:LPHIDTouchPhaseDown];
    down.delayAfter = 0.085; // a real tap holds long enough to be recognized
    LPHIDStep *up = [LPHIDStep stepWithX:x y:y phase:LPHIDTouchPhaseUp];
    return @[ down, up ];
}

+ (NSArray<LPHIDStep *> *)horizontalSwipeFromX:(CGFloat)fromX toX:(CGFloat)toX
                                              y:(CGFloat)y count:(NSInteger)count {
    NSMutableArray *steps = [NSMutableArray arrayWithCapacity:count + 2];
    LPHIDStep *down = [LPHIDStep stepWithX:fromX y:y phase:LPHIDTouchPhaseDown];
    down.delayAfter = 0.03;
    [steps addObject:down];

    for (NSInteger i = 1; i <= count; i++) {
        CGFloat progress = (CGFloat)i / (CGFloat)count;
        CGFloat x = fromX + (toX - fromX) * progress;
        [steps addObject:[LPHIDStep stepWithX:x y:y phase:LPHIDTouchPhaseMove]];
    }
    [steps addObject:[LPHIDStep stepWithX:toX y:y phase:LPHIDTouchPhaseUp]];
    return steps;
}

+ (NSArray<LPHIDStep *> *)verticalSwipeFromY:(CGFloat)fromY toY:(CGFloat)toY
                                            x:(CGFloat)x count:(NSInteger)count {
    NSMutableArray *steps = [NSMutableArray arrayWithCapacity:count + 2];
    LPHIDStep *down = [LPHIDStep stepWithX:x y:fromY phase:LPHIDTouchPhaseDown];
    down.delayAfter = 0.03;
    [steps addObject:down];

    for (NSInteger i = 1; i <= count; i++) {
        CGFloat progress = (CGFloat)i / (CGFloat)count;
        CGFloat y = fromY + (toY - fromY) * progress;
        [steps addObject:[LPHIDStep stepWithX:x y:y phase:LPHIDTouchPhaseMove]];
    }
    [steps addObject:[LPHIDStep stepWithX:x y:toY phase:LPHIDTouchPhaseUp]];
    return steps;
}

+ (NSArray<LPHIDStep *> *)sequenceForKind:(LPBackKind)kind
                              screenSize:(CGSize)size
                                settings:(LPSettings *)settings {
    if (kind == LPBackKindPop) {
        // System interactivePopGestureRecognizer is a LEFT-edge, rightward pan.
        // The user's right-edge leftward swipe is only the trigger; the actual
        // animation is Apple's own, so no app is modified.
        if (settings.popMethod == 1) return [self tapAtX:28.0 y:[self topBarY]];
        return [self horizontalSwipeFromX:3.0
                                     toX:size.width * 0.72
                                       y:size.height * 0.45
                                   count:12];
    }

    // Dismissal: iOS 13+ sheets close when grabbed near the top and pulled down.
    if (settings.dismissMethod == 1) return [self tapAtX:28.0 y:[self topBarY]];
    CGFloat startY = MAX(60.0, size.height * 0.12);
    return [self verticalSwipeFromY:startY
                                toY:size.height * 0.62
                                  x:size.width * 0.5
                              count:12];
}

@end
