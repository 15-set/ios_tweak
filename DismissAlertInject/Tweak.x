#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>

// DismissAlert 扩展：屏蔽「注入插件在 App 内弹的自定义营销弹窗」
// v1.0.5：修复误删（去掉「免费插件」等宽泛词，只保留独有强特征），
//         增加 TEXT 只读诊断（UILabel/UIButton 设置时记录可疑文案），抓弹窗真实内容。

static NSString * const DAInjectTag = @"[DismissAlertInject]";
static NSString * const DALogPath  = @"/var/mobile/Media/DismissAlertInject.log";
static char DADiagKey;
static NSInteger DATickCount = 0;
static NSInteger DADiagCount = 0;

static void DALog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", DAInjectTag, msg];
    NSLog(@"%@", line);
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:DALogPath]) {
            [fm createFileAtPath:DALogPath contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:DALogPath];
        if (fh) {
            [fh seekToEndOfFile];
            unsigned long long off = [fh offsetInFile];
            if (off > 200000) { [fh truncateFileAtOffset:0]; off = 0; }
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {
        // 日志失败不影响拦截
    }
}

static BOOL DAStringContains(NSString *s, NSString *sub) {
    return s.length > 0 && sub.length > 0 && [s rangeOfString:sub].location != NSNotFound;
}

// 只保留「注入插件营销弹窗」独有的强特征文案。
// 注意：像「免费插件」「禁止售卖」「进入应用」这类词在 Sileo / iCleaner 的正常
// 页面里也会出现（v1.0.4 就是这样把 UITransitionView/UICollectionView 误删的），
// 因此一律不再作为单独命中条件。
static NSArray *DAUniquePhrases(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            @"欢迎使用白嫖哥收集免费插件",
            @"白嫖哥收集免费插件",
            @"白嫖哥",
            @"TG资源交流群",
            @"TG资源频道文件群",
            @"TG资源群"
        ];
    });
    return a;
}

// 组合特征：必须同时出现多条才算，单条绝不删除
static BOOL DAIsInjectPopupText(NSString *text) {
    if (text.length == 0) return NO;
    for (NSString *p in DAUniquePhrases()) {
        if (DAStringContains(text, p)) return YES;
    }
    BOOL warm = DAStringContains(text, @"温馨提示");
    BOOL enter = DAStringContains(text, @"进入应用");
    BOOL study = DAStringContains(text, @"学习和研究");
    BOOL biz = DAStringContains(text, @"商业用途");
    BOOL illegal = DAStringContains(text, @"非法用途");
    if (warm && enter) return YES;
    if (study && biz && illegal) return YES;
    return NO;
}

static void DACollectTextFromView(UIView *view, NSMutableString *out, NSInteger depth, NSInteger *nodes) {
    if (!view || depth > 12 || *nodes > 800) return;
    (*nodes)++;

    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)view;
        if (l.text.length) [out appendFormat:@" %@", l.text];
        if (l.attributedText.string.length) [out appendFormat:@" %@", l.attributedText.string];
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)view;
        if (b.currentTitle.length) [out appendFormat:@" %@", b.currentTitle];
        if (b.currentAttributedTitle.string.length) [out appendFormat:@" %@", b.currentAttributedTitle.string];
    } else if ([view isKindOfClass:[UITextView class]]) {
        UITextView *t = (UITextView *)view;
        if (t.text.length) [out appendFormat:@" %@", t.text];
        if (t.attributedText.string.length) [out appendFormat:@" %@", t.attributedText.string];
    } else if ([view isKindOfClass:[UITextField class]]) {
        UITextField *t = (UITextField *)view;
        if (t.text.length) [out appendFormat:@" %@", t.text];
        if (t.attributedText.string.length) [out appendFormat:@" %@", t.attributedText.string];
    }

    NSString *al = view.accessibilityLabel;
    if (al.length && al.length < 200) [out appendFormat:@" %@", al];
    NSString *av = view.accessibilityValue;
    if (av.length && av.length < 200) [out appendFormat:@" %@", av];

    NSArray *subs = [view subviews];
    for (UIView *sub in subs) {
        DACollectTextFromView(sub, out, depth + 1, nodes);
    }
}

static NSString *DACollectText(UIView *view) {
    NSMutableString *text = [NSMutableString string];
    NSInteger nodes = 0;
    DACollectTextFromView(view, text, 0, &nodes);
    return text;
}

static BOOL DAIsInjectPopupView(UIView *view) {
    if (!view || [view isHidden]) return NO;
    NSString *text = DACollectText(view);
    if (DAIsInjectPopupText(text)) return YES;
    // 诊断：命中可疑词但不满足判定规则时，只记录少量样本
    if (DADiagCount < 20 &&
        (DAStringContains(text, @"进入应用") || DAStringContains(text, @"TG") ||
         DAStringContains(text, @"免费") || DAStringContains(text, @"温馨提示"))) {
        DADiagCount++;
        NSString *sample = text.length > 180 ? [text substringToIndex:180] : text;
        DALog([NSString stringWithFormat:@"CANDIDATE class=%@ text=%@",
               NSStringFromClass([view class]), sample]);
    }
    return NO;
}

static void DARemovePopup(UIView *view, NSString *where) {
    if (!view) return;
    DALog([NSString stringWithFormat:@"REMOVE %@ class=%@", where, NSStringFromClass([view class])]);
    view.hidden = YES;
    view.userInteractionEnabled = NO;
    [view removeFromSuperview];
}

static NSString *DATrunc(NSString *s) {
    return s.length > 220 ? [s substringToIndex:220] : (s ?: @"");
}

// 只读诊断：每个 window 第一次被扫到时记录类、层级、子视图与文字，不修改任何视图
static void DADiagnoseWindow(UIWindow *w) {
    if (!w) return;
    if ([objc_getAssociatedObject(w, &DADiagKey) boolValue]) return;
    objc_setAssociatedObject(w, &DADiagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *classes = [NSMutableArray array];
    NSInteger count = 0;
    for (UIView *v in [w subviews]) {
        if (count++ >= 8) break;
        [classes addObject:NSStringFromClass([v class])];
    }
    NSMutableString *text = [NSMutableString string];
    NSInteger nodes = 0;
    DACollectTextFromView(w, text, 0, &nodes);
    DALog([NSString stringWithFormat:@"WINDOW class=%@ level=%.0f hidden=%d subs=%@ text=%@",
           NSStringFromClass([w class]), [w windowLevel], [w isHidden],
           [classes componentsJoinedByString:@","], DATrunc(text)]);
}

@interface DAInjectScanner : NSObject
+ (void)start;
+ (void)tick;
@end

@implementation DAInjectScanner
+ (void)start {
    static NSTimer *timer;
    if (!timer) {
        timer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                 target:self
                                               selector:@selector(tick)
                                               userInfo:nil
                                                repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    }
}
+ (void)tick {
    DATickCount++;
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray *windows = [app windows];
#pragma clang diagnostic pop
    if (DATickCount % 200 == 0 || DATickCount == 1) {
        DALog([NSString stringWithFormat:@"TICK windows=%lu", (unsigned long)windows.count]);
    }
    for (UIWindow *w in windows) {
        DADiagnoseWindow(w);
        for (UIView *v in [[w subviews] copy]) {
            if (DAIsInjectPopupView(v)) {
                DARemovePopup(v, @"window");
            }
        }
        UIViewController *rv = [w rootViewController];
        UIView *rvView = [rv view];
        if (rvView) {
            for (UIView *v in [[rvView subviews] copy]) {
                if (DAIsInjectPopupView(v)) {
                    DARemovePopup(v, @"rootvc");
                }
            }
        }
    }
}
@end

// 只读诊断：任何文字被设置时，若含可疑词就记录。这样即使弹窗 view 不在 window 列表里、
// 或文字是后设置的，也能看到它到底写了什么。不做任何修改。
static void DALogSuspiciousText(NSString *t, NSString *kind) {
    if (t.length == 0) return;
    static NSInteger logged = 0;
    if (logged >= 60) return;
    if (DAStringContains(t, @"免费") || DAStringContains(t, @"进入应用") ||
        DAStringContains(t, @"TG") || DAStringContains(t, @"温馨提示") ||
        DAStringContains(t, @"白嫖") || DAStringContains(t, @"群")) {
        logged++;
        DALog([NSString stringWithFormat:@"TEXT %@ %@", kind, DATrunc(t)]);
    }
}

%hook UILabel
- (void)setText:(NSString *)text {
    %orig;
    DALogSuspiciousText(text, @"UILabel");
}
%end

%hook UIButton
- (void)setTitle:(NSString *)title forState:(UIControlState)state {
    %orig;
    if (state == UIControlStateNormal) DALogSuspiciousText(title, @"UIButton");
}
%end

%hook UIViewController

- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if (vc && [vc respondsToSelector:@selector(loadViewIfNeeded)]) {
        [vc loadViewIfNeeded];
        UIView *v = [vc view];
        if (DAIsInjectPopupView(v)) {
            DALog([NSString stringWithFormat:@"SUPPRESS present class=%@", NSStringFromClass([vc class])]);
            v.hidden = YES;
            if (completion) completion();
            return;
        }
    }
    %orig;
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if ([self isKindOfClass:[UIAlertController class]]) {
        UIAlertController *ac = (UIAlertController *)self;
        NSString *text = [NSString stringWithFormat:@"%@ %@", [ac title] ?: @"", [ac message] ?: @""];
        if (DAIsInjectPopupText(text)) {
            DALog(@"SUPPRESS alertcontroller appear");
            self.view.hidden = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self dismissViewControllerAnimated:NO completion:nil];
            });
            return;
        }
    }
    UIView *v = [self view];
    if (!v) return;
    for (UIView *sub in [[v subviews] copy]) {
        if (DAIsInjectPopupView(sub)) {
            DARemovePopup(sub, @"viewDidAppear");
        }
    }
}

%end

%hook UIAlertController

- (void)viewDidLoad {
    %orig;
    NSString *text = [NSString stringWithFormat:@"%@ %@", [self title] ?: @"", [self message] ?: @""];
    if (DAIsInjectPopupText(text)) {
        DALog(@"SUPPRESS alertcontroller load");
        self.view.hidden = YES;
    }
}

%end

%hook UIAlertView

- (void)show {
    NSString *text = [NSString stringWithFormat:@"%@ %@", [self title] ?: @"", [self message] ?: @""];
    if (DAIsInjectPopupText(text)) {
        DALog(@"SUPPRESS alertview");
        [self setHidden:YES];
        return;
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
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
        DALog([NSString stringWithFormat:@"ACTIVE bundle=%@", bid]);
    });
}
