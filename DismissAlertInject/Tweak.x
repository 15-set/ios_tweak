#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <substrate.h>

// DismissAlert 扩展：屏蔽「注入插件在 App 内弹的自定义营销弹窗」
// v1.0.3：不再依赖 [UIApplication windows]（SpringBoard 下可能为 nil），
//         直接跟踪所有 UIWindow 实例；补 WKWebView HTML 文案拦截；详细记录窗口内容。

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
            if (off > 300000) { [fh truncateFileAtOffset:0]; off = 0; }
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {
    }
}

static BOOL DAStringContains(NSString *s, NSString *sub) {
    return s.length > 0 && sub.length > 0 && [s rangeOfString:sub].location != NSNotFound;
}

static NSArray *DAUniquePhrases(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            @"欢迎使用白嫖哥收集免费插件", @"白嫖哥",
            @"TG资源交流群", @"TG资源频道文件群", @"TG资源群", @"资源交流群",
            @"本功能完全免费", @"软件请勿售卖", @"免费插件", @"收集免费插件",
            @"禁止售卖"
        ];
    });
    return a;
}

static NSArray *DAWeakPhrases(void) {
    static NSArray *a;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        a = @[
            @"进入应用", @"温馨提示", @"学习和研究", @"商业用途",
            @"非法用途", @"一切后果", @"版权争议", @"法律责任",
            @"谢谢理解", @"本程序免费使用", @"免责声明", @"立即进入",
            @"点击进群", @"免费使用", @"仅供学习"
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
    BOOL hasEnter = NO;
    for (NSString *p in DAWeakPhrases()) {
        if (DAStringContains(text, p)) {
            weak++;
            if ([p isEqualToString:@"进入应用"]) hasEnter = YES;
        }
    }
    return weak >= 2 || (hasEnter && weak >= 1);
}

static void DACollectTextFromView(UIView *view, NSMutableString *out, NSInteger depth, NSInteger *nodes) {
    if (!view || depth > 14 || *nodes > 1200) return;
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

    for (UIView *sub in [view subviews]) {
        DACollectTextFromView(sub, out, depth + 1, nodes);
    }
}

static NSString *DACollectText(UIView *view) {
    NSMutableString *text = [NSMutableString string];
    NSInteger nodes = 0;
    DACollectTextFromView(view, text, 0, &nodes);
    return text;
}

static NSString *DATrunc(NSString *s) {
    return s.length > 220 ? [s substringToIndex:220] : (s ?: @"");
}

static NSHashTable *DAWindowStore(void) {
    static NSHashTable *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [NSHashTable weakObjectsHashTable];
    });
    return store;
}

static void DARegisterWindow(UIWindow *w) {
    if (w) [DAWindowStore() addObject:w];
}

static BOOL DAIsInjectPopupView(UIView *view) {
    if (!view || [view isHidden]) return NO;
    NSString *text = DACollectText(view);
    if (DAIsInjectPopupText(text)) return YES;
    if (DADiagCount < 40 &&
        (DAStringContains(text, @"进入应用") || DAStringContains(text, @"TG") ||
         DAStringContains(text, @"免费") || DAStringContains(text, @"温馨提示"))) {
        DADiagCount++;
        DALog([NSString stringWithFormat:@"CANDIDATE class=%@ text=%@",
               NSStringFromClass([view class]), DATrunc(text)]);
    }
    return NO;
}

static void DARemovePopup(UIView *view, NSString *where) {
    if (!view) return;
    DALog([NSString stringWithFormat:@"REMOVE %@ class=%@",
           where, NSStringFromClass([view class])]);
    view.hidden = YES;
    view.userInteractionEnabled = NO;
    [view removeFromSuperview];
}

// 每个 window 第一次被扫到时，记录它的类、level、子视图类与文本，便于定位弹窗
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
    NSString *text = DACollectText(w);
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
    NSArray *wins = [[DAWindowStore() allObjects] copy];

    UIApplication *app = [UIApplication sharedApplication];
    if (app) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray *appWins = [app windows];
#pragma clang diagnostic pop
        for (UIWindow *w in appWins) {
            DARegisterWindow(w);
            if (![wins containsObject:w]) wins = [wins arrayByAddingObject:w];
        }
    }

    if (DATickCount % 200 == 0 || DATickCount == 1) {
        DALog([NSString stringWithFormat:@"TICK windows=%lu", (unsigned long)wins.count]);
    }

    for (UIWindow *w in wins) {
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

- (instancetype)initWithFrame:(CGRect)frame {
    self = %orig;
    DARegisterWindow(self);
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = %orig;
    DARegisterWindow(self);
    return self;
}

- (void)makeKeyAndVisible {
    DARegisterWindow(self);
    %orig;
}

- (void)becomeKeyWindow {
    DARegisterWindow(self);
    %orig;
}

- (void)addSubview:(UIView *)view {
    DARegisterWindow(self);
    if (DAIsInjectPopupView(view)) {
        DARemovePopup(view, @"addSubview");
        return;
    }
    %orig;
}

%end

// WKWebView 里用 HTML 渲染的弹窗
static IMP DAOrigLoadHTML = NULL;
static void DAHookedLoadHTML(id self, SEL _cmd, NSString *html, NSURL *baseURL) {
    if (DAIsInjectPopupText(html)) {
        DALog(@"SUPPRESS webview html");
        html = @"";
    }
    if (DAOrigLoadHTML) {
        ((void (*)(id, SEL, id, id))DAOrigLoadHTML)(self, _cmd, html, baseURL);
    }
}

%ctor {
    %init;
    Class wk = NSClassFromString(@"WKWebView");
    if (wk) {
        MSHookMessageEx(wk, @selector(loadHTMLString:baseURL:),
                        (IMP)DAHookedLoadHTML, &DAOrigLoadHTML);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [DAInjectScanner start];
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
        DALog([NSString stringWithFormat:@"ACTIVE bundle=%@", bid]);
    });
}
