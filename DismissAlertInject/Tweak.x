#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// DismissAlert 扩展：屏蔽「注入插件在 App 内弹的自定义营销弹窗」
// 保留原 DismissAlert 的全部功能，只增加本 dylib，注入所有 UIKit App。

static NSString * const DAInjectTag = @"[DismissAlertInject]";

static BOOL DAStringContains(NSString *s, NSString *sub) {
    return s.length > 0 && sub.length > 0 && [s rangeOfString:sub].location != NSNotFound;
}

// 这类弹窗的独有文案：命中任意一条即可判定
static NSArray *DAUniquePhrases(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            @"欢迎使用白嫖哥收集免费插件",
            @"TG资源交流群",
            @"TG资源频道文件群",
            @"本功能完全免费",
            @"软件请勿售卖",
            @"免费插件",
            @"禁止售卖"
        ];
    });
    return a;
}

// 辅助文案：需要凑够 3 条才算，避免误伤正常 App 的「温馨提示/进入应用」
static NSArray *DAWeakPhrases(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            @"进入应用", @"温馨提示", @"学习和研究", @"商业用途",
            @"非法用途", @"一切后果", @"版权争议", @"法律责任",
            @"谢谢理解", @"本程序免费使用"
        ];
    });
    return a;
}

static BOOL DAIsInjectPopupText(NSString *text) {
    if (text.length == 0) return NO;
    for (NSString *p in DAUniquePhrases()) {
        if (DAStringContains(text, p)) return YES;
    }
    NSInteger weak = 0;
    for (NSString *p in DAWeakPhrases()) {
        if (DAStringContains(text, p)) weak++;
    }
    return weak >= 3;
}

static void DACollectTextFromView(UIView *view, NSMutableString *out, NSInteger depth, NSInteger *nodes) {
    if (!view || depth > 10 || *nodes > 500) return;
    (*nodes)++;

    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)view text];
        if (t.length) [out appendFormat:@" %@", t];
    } else if ([view isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)view currentTitle];
        if (t.length) [out appendFormat:@" %@", t];
    } else if ([view isKindOfClass:[UITextView class]]) {
        NSString *t = [(UITextView *)view text];
        if (t.length) [out appendFormat:@" %@", t];
    } else if ([view isKindOfClass:[UITextField class]]) {
        NSString *t = [(UITextField *)view text];
        if (t.length) [out appendFormat:@" %@", t];
    }

    for (UIView *sub in [view subviews]) {
        DACollectTextFromView(sub, out, depth + 1, nodes);
    }
}

static BOOL DAIsInjectPopupView(UIView *view) {
    if (!view || [view isHidden]) return NO;
    NSMutableString *text = [NSMutableString string];
    NSInteger nodes = 0;
    DACollectTextFromView(view, text, 0, &nodes);
    return DAIsInjectPopupText(text);
}

static void DARemovePopup(UIView *view, NSString *where) {
    if (!view) return;
    NSLog(@"%@ REMOVE %@ class=%@", DAInjectTag, where, NSStringFromClass([view class]));
    view.hidden = YES;
    view.userInteractionEnabled = NO;
    [view removeFromSuperview];
}

@interface DAInjectScanner : NSObject
+ (void)start;
+ (void)tick;
@end

@implementation DAInjectScanner
+ (void)start {
    [NSTimer scheduledTimerWithTimeInterval:0.25
                                     target:self
                                   selector:@selector(tick)
                                   userInfo:nil
                                    repeats:YES];
}
+ (void)tick {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray *windows = [app windows];
#pragma clang diagnostic pop
    for (UIWindow *w in windows) {
        for (UIView *v in [[w subviews] copy]) {
            if (DAIsInjectPopupView(v)) {
                DARemovePopup(v, @"window");
            }
        }
    }
}
@end

%hook UIViewController

- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if (vc && [vc respondsToSelector:@selector(loadViewIfNeeded)]) {
        [vc loadViewIfNeeded];
        if (DAIsInjectPopupView([vc view])) {
            NSLog(@"%@ SUPPRESS present class=%@", DAInjectTag, NSStringFromClass([vc class]));
            if (completion) completion();
            return;
        }
    }
    %orig;
}

%end

%hook UIWindow

- (void)addSubview:(UIView *)view {
    if (DAIsInjectPopupView(view)) {
        DARemovePopup(view, @"addSubview");
        return;
    }
    %orig;
}

%end

%ctor {
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        [DAInjectScanner start];
        NSLog(@"%@ ACTIVE", DAInjectTag);
    });
}
