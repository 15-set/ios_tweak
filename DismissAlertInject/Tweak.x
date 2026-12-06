#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>

// DismissAlert 扩展：屏蔽「注入插件在 App 启动时弹的营销弹窗」
// v1.1.0（修复误伤评论区）：
//   1) 只在 App 启动后 10 秒窗口期内拦截，窗口期一过立即停止所有 hook 的拦截；
//   2) 移除「温馨提示+进入应用」「学习和研究+商业用途+非法用途」组合判定——
//      这类免责声明在评论区极常见，是「评论区点不开」的直接原因；
//   3) 高层级 UIWindow 不再因层级高就被隐藏：只有视图树含独有营销文案才处理，
//      且只 hidden、不 removeFromSuperview，避免破坏正常视图层级。

static NSString * const DAInjectTag = @"[DismissAlertInject]";
static NSString * const DALogPath  = @"/var/mobile/Media/DismissAlertInject.log";
static char DADiagKey;
static NSInteger DATickCount = 0;
static NSInteger DADiagCount = 0;
static NSInteger DATextLogCount = 0;

// 启动窗口期：只有这段时间内才拦截，之后彻底放行，保证正常界面不受影响
static CFAbsoluteTime DABootTime = 0;
static BOOL DAStopped = NO;
static const NSTimeInterval DAWindowSeconds = 10.0;

static BOOL DAActive(void) {
    if (DAStopped || DABootTime <= 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - DABootTime) <= DAWindowSeconds;
}

// 日志写两处：主路径 + /tmp 备份。
// 「日志没更新」时，/tmp 备份能区分：是 dylib 没加载，还是主路径写不进去。
static NSString * const DABakLogPath = @"/tmp/DismissAlertInject.log";

static void DAWriteLine(NSString *path, NSString *line) {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:nil attributes:nil];
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            unsigned long long off = [fh offsetInFile];
            if (off > 200000) { [fh truncateFileAtOffset:0]; }
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) {
        // 日志失败不影响拦截
    }
}

static void DALog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", DAInjectTag, msg];
    NSLog(@"%@", line);
    DAWriteLine(DALogPath, line);
    DAWriteLine(DABakLogPath, line);
}

static BOOL DAStringContains(NSString *s, NSString *sub) {
    return s.length > 0 && sub.length > 0 && [s rangeOfString:sub].location != NSNotFound;
}

// 只有这些独有强特征才拦截，避免误删 Sileo/iCleaner/评论区正常界面
// v1.1.0：只保留注入插件独有的营销文案；移除了「温馨提示+进入应用」和
// 「学习和研究+商业用途+非法用途」这两组组合判定（评论区免责声明会命中）。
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

// 只认独有强特征；且只在 App 启动窗口期内生效
static BOOL DAIsInjectPopupText(NSString *text) {
    if (!DAActive() || text.length == 0) return NO;
    for (NSString *p in DAUniquePhrases()) {
        if (DAStringContains(text, p)) return YES;
    }
    return NO;
}

// 按钮上出现的独有文字：命中即认为其所属 view 是营销弹窗，直接隐藏整块容器
static BOOL DAIsPopupButtonTitle(NSString *t) {
    if (!DAActive() || t.length == 0) return NO;
    return DAStringContains(t, @"TG资源交流群") ||
           DAStringContains(t, @"TG资源频道文件群") ||
           DAStringContains(t, @"白嫖哥");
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
    if (!DAActive() || !view || [view isHidden]) return NO;
    NSString *text = DACollectText(view);
    if (DAIsInjectPopupText(text)) return YES;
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
    if (!DAActive() || !view) return;
    DALog([NSString stringWithFormat:@"REMOVE %@ class=%@", where, NSStringFromClass([view class])]);
    // v1.1.0：只隐藏不移除。removeFromSuperview 会破坏正常视图层级，可能让评论区等界面点不动。
    view.hidden = YES;
    view.userInteractionEnabled = NO;
}

// 从一个命中独有文字的按钮/标签向上找到弹窗容器并整体隐藏。
// 优先找接近全屏的遮罩容器，其次找居中的白色卡片。
static void DAHidePopupFromAnchor(UIView *anchor, NSString *where) {
    if (!DAActive() || !anchor) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!DAActive()) return;
        UIView *v = anchor;
        UIView *card = nil;
        UIView *container = nil;
        NSInteger steps = 0;
        CGFloat sw = [UIScreen mainScreen].bounds.size.width;
        CGFloat sh = [UIScreen mainScreen].bounds.size.height;
        while (v && steps++ < 12) {
            if ([v isKindOfClass:[UIWindow class]]) break;
            CGRect f = [v frame];
            if (f.size.width >= sw * 0.5 && f.size.width <= sw * 1.05 &&
                f.size.height >= 150 && f.size.height <= sh * 0.92 && !card) {
                card = v;
            }
            if (f.size.width >= sw * 0.85 && f.size.height >= sh * 0.85) {
                container = v;
            }
            v = [v superview];
        }
        UIView *target = container ?: (card ?: nil);
        if (!target) {
            DALog([NSString stringWithFormat:@"HIT %@ no container, class=%@", where, NSStringFromClass([anchor class])]);
            return;
        }
        DARemovePopup(target, where);
    });
}

static NSString *DATrunc(NSString *s) {
    return s.length > 220 ? [s substringToIndex:220] : (s ?: @"");
}

// 递归 dump 整个视图树：类名 / frame / 可见性 / 所有文字 / 图片 / WebView
// 目标：弹窗文字抓不到时，靠结构（class 名、尺寸、层级）识别它
static void DADumpTree(UIView *v, NSString *pad, NSMutableString *out,
                       NSInteger depth, NSInteger *nodes) {
    if (!v || depth > 16 || *nodes > 300) return;
    (*nodes)++;
    CGRect f = [v frame];
    [out appendFormat:@"\n%@%@ [%.0f,%.0f %.0fx%.0f] hid=%d alpha=%.1f",
     pad, NSStringFromClass([v class]), f.origin.x, f.origin.y,
     f.size.width, f.size.height, [v isHidden], [v alpha]];

    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (l.text.length) [out appendFormat:@" text=%@", DATrunc(l.text)];
        if (l.attributedText.string.length) [out appendFormat:@" attr=%@", DATrunc(l.attributedText.string)];
    } else if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        if (b.currentTitle.length) [out appendFormat:@" title=%@", DATrunc(b.currentTitle)];
        if (b.currentAttributedTitle.string.length) [out appendFormat:@" attrTitle=%@", DATrunc(b.currentAttributedTitle.string)];
    } else if ([v isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)v;
        [out appendFormat:@" imgSize=%@", NSStringFromCGSize(iv.image.size)];
    }

    NSString *cls = NSStringFromClass([v class]);
    if ([cls rangeOfString:@"WebView"].location != NSNotFound) {
        [out appendString:@" <<WEBVIEW>>"];
    }

    NSString *nextPad = [pad stringByAppendingString:@"  "];
    for (UIView *sub in [v subviews]) {
        DADumpTree(sub, nextPad, out, depth + 1, nodes);
    }
}

static NSString *DALongTrunc(NSString *s, NSUInteger lim) {
    if (!s) return @"";
    return s.length > lim ? [s substringToIndex:lim] : s;
}

// 可疑悬浮营销窗：裸 UIWindow + 高层级（系统窗口都有 SB*/_* 专名，不会命中）
// 日志里 SpringBoard 出现两个 `UIWindow level=999 hidden=0 subs=UIView text=`，
// 系统自身窗口绝不会用裸 UIWindow + 999，判定为注入插件弹窗。
static BOOL DAIsFloatingPopupWindow(UIWindow *w, NSString **reasonOut) {
    if (!DAActive() || !w || [w isHidden]) return NO;
    NSString *cls = NSStringFromClass([w class]);
    // 必须是裸 UIWindow，放过所有系统专名窗口（SBWindow/_SB.../UITextEffectsWindow...）
    if (![cls isEqualToString:@"UIWindow"]) return NO;
    CGFloat level = [w windowLevel];
    if (level < 900) return NO;
    if (reasonOut) *reasonOut = [NSString stringWithFormat:@"level=%.0f", level];
    return YES;
}

static char DAFloatHandledKey;

// v1.1.0：悬浮窗不再「层级高就隐藏」。
// 评论区浮层、输入框、分享面板都可能是高层级裸 UIWindow，直接隐藏会让界面点不动。
// 现在必须同时满足：启动窗口期内 + 窗口视图树里抓到独有营销文案，才隐藏；否则只 dump 日志。
static void DAHandleFloatingWindow(UIWindow *w) {
    if (!DAActive() || !w) return;
    if ([objc_getAssociatedObject(w, &DAFloatHandledKey) boolValue]) return;
    objc_setAssociatedObject(w, &DAFloatHandledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSMutableString *tree = [NSMutableString string];
    NSInteger nodes = 0;
    DADumpTree(w, @"", tree, 0, &nodes);
    NSString *reason = @"";
    DAIsFloatingPopupWindow(w, &reason);
    DALog([NSString stringWithFormat:@"FLOATWIN %@ nodes=%ld tree=%@",
           reason, (long)nodes, DALongTrunc(tree, 3000)]);

    // 关键：只有含独有营销文案才真正隐藏，其余一律放行
    NSString *wtxt = DACollectText(w);
    if (!DAIsInjectPopupText(wtxt)) {
        DALog(@"FLOATWIN skip (no unique phrase)");
        return;
    }
    DALog(@"FLOATWIN hidden (marketing text)");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!DAActive()) return;
        w.hidden = YES;
        w.userInteractionEnabled = NO;
    });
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
    // 窗口期结束：停止定时器，之后所有扫描与拦截都不再发生
    if (!DAActive()) {
        if (!DAStopped) {
            DAStopped = YES;
            DALog(@"WINDOW CLOSED - all injection blocking disabled from now on");
        }
        return;
    }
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
        NSString *floatReason = nil;
        if (DAIsFloatingPopupWindow(w, &floatReason)) {
            DAHandleFloatingWindow(w);
            continue;
        }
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

// 只读诊断：文字被设置时若含可疑词就记录，方便确认弹窗真实内容
static void DALogSuspiciousText(NSString *t, NSString *kind) {
    if (!DAActive() || t.length == 0) return;
    if (DATextLogCount >= 60) return;
    if (DAStringContains(t, @"免费") || DAStringContains(t, @"进入应用") ||
        DAStringContains(t, @"TG") || DAStringContains(t, @"温馨提示") ||
        DAStringContains(t, @"白嫖") || DAStringContains(t, @"群")) {
        DATextLogCount++;
        DALog([NSString stringWithFormat:@"TEXT %@ %@", kind, DATrunc(t)]);
    }
}

%hook UILabel

- (void)setText:(NSString *)text {
    %orig;
    DALogSuspiciousText(text, @"UILabel");
}

// 关键新增：艺术字弹窗用 attributedText 渲染，旧版完全抓不到
- (void)setAttributedText:(NSAttributedString *)attributedText {
    %orig;
    NSString *t = [attributedText string];
    DALogSuspiciousText(t, @"UILabel.attr");
    if (DAIsPopupButtonTitle(t) || DAIsInjectPopupText(t)) {
        DALog([NSString stringWithFormat:@"HIT label.attr text=%@", DATrunc(t)]);
        DAHidePopupFromAnchor(self, @"label.attr");
    }
}

%end

%hook UIButton

- (void)setTitle:(NSString *)title forState:(UIControlState)state {
    %orig;
    if (state == UIControlStateNormal) {
        DALogSuspiciousText(title, @"UIButton");
        if (DAIsPopupButtonTitle(title)) {
            DALog([NSString stringWithFormat:@"HIT button text=%@", DATrunc(title)]);
            DAHidePopupFromAnchor(self, @"button");
        }
    }
}

// 关键新增：紫色按钮很可能是 attributedTitle
- (void)setAttributedTitle:(NSAttributedString *)title forState:(UIControlState)state {
    %orig;
    if (state == UIControlStateNormal) {
        NSString *t = [title string];
        DALogSuspiciousText(t, @"UIButton.attr");
        if (DAIsPopupButtonTitle(t)) {
            DALog([NSString stringWithFormat:@"HIT button.attr text=%@", DATrunc(t)]);
            DAHidePopupFromAnchor(self, @"button.attr");
        }
    }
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
    // 启动窗口期从这里开始计时：只在 App 刚打开的 10 秒内拦截
    DABootTime = CFAbsoluteTimeGetCurrent();
    // 同步写：不依赖 runloop/timer，dylib 一加载必留痕，用于确认「到底注入没注入」
    NSString *bid0 = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    DALog([NSString stringWithFormat:@"BOOT v1.1.0 bundle=%@", bid0]);
    dispatch_async(dispatch_get_main_queue(), ^{
        [DAInjectScanner start];
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
        DALog([NSString stringWithFormat:@"ACTIVE bundle=%@", bid]);
    });
}
