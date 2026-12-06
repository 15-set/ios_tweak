// ============================================================================
// 弹窗自动点击 (AlertClick) — Tweak 核心逻辑
// 目标环境：Dopamine RootHide（隐根） / iOS 15.3.1 / iphoneos-arm64e
// ============================================================================
//
// 功能总览：
//   1. 总开关：一键开启/关闭全部功能。
//   2. 生效范围：只在用户手动加入白名单的 App（Bundle ID）内运行，其余 App 一律不处理。
//   3. 规则引擎：内置默认示例规则；用户可编辑/删除/新增。每条规则字段全部可编辑。
//   4. 匹配模式：
//        - 仅标准 Alert：只 Hook UIAlertController，标题+消息匹配后自动点击目标按钮。
//        - 仅 UI 遍历：只遍历 UIView 树，同时命中"特征文字"+"目标按钮文字"才点击。
//        - 自动：优先标准 Alert；未命中再走 UI 遍历兜底。
//   5. 无匹配规则的弹窗/界面完全不干预 —— 绝不误关评论区等正常界面。
//
// ★★★ 能力限制（务必知悉）★★★
//   - 标准匹配【只支持 UIAlertController】。UIAlertView 等旧式弹窗不在支持范围。
//   - UI 遍历属于【兜底方案】：仅当视图树里【同时】出现规则配置的"特征文字"
//     和"目标按钮文字"才会点击，目的是避免误伤评论区/正常界面。
//   - 下列情形 UI 遍历可能【识别失败】：
//       a. 插件更新界面布局（类名/层级/文案变化）；
//       b. SwiftUI 实现的弹窗（视图不落在可读的 UIKit 文字控件里）；
//       c. 网页弹窗（WKWebView 内的 H5 弹窗，UIKit 遍历读不到 DOM 文字）。
//   - 日志页可抓取遍历到的文字，用于为上述情形补充新规则。
// ============================================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ---------------------------------------------------------------------------
// 配置常量：偏好域与日志
// ---------------------------------------------------------------------------
// 用 CFPreferences 读写沙盒外的偏好域：注入到第三方 App 的 dylib 受沙盒限制，
// 直接写 /var/mobile/Media 之类路径会失败（旧版 dismissalert 日志为空的根因）。
// CFPreferences 走系统 cfprefsd，设置面板（Preferences 进程）与注入进程能共享同一份 plist。
static NSString * const ACPrefsDomain = @"com.king.alertclick.prefs";
static NSString * const ACLogKey      = @"runtimeLog";
static NSString * const ACLogFile     = @"/var/mobile/Library/Preferences/com.king.alertclick.log";

// 规则字段（全部用户可编辑）
//   alertTitle    : 标准 Alert 标题匹配（子串）
//   alertMessage  : 标准 Alert 消息匹配（子串）
//   featureText   : UI 遍历特征文字（子串，兜底识别自定义弹窗）
//   targetButton  : 目标按钮文字（子串，例如"取消"）
//   delay         : 点击延时 0.3~1.5s
//   mode          : 0=仅标准Alert  1=仅UI遍历  2=自动
//   enabled       : 该规则自身开关（BOOL，缺省 YES）
//
// 默认示例规则（首次安装写入，用户可直接改/删/新增）

// ---------------------------------------------------------------------------
// 偏好读写（CFPreferences，跨进程共享）
// ---------------------------------------------------------------------------
static id ACGetPref(NSString *key) {
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)ACPrefsDomain));
}
static void ACSetPref(NSString *key, id value) {
    if (value) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFTypeRef)value,
                                 (__bridge CFStringRef)ACPrefsDomain);
    } else {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL,
                                 (__bridge CFStringRef)ACPrefsDomain);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)ACPrefsDomain);
}

static BOOL ACMasterOn(void) {
    id v = ACGetPref(@"masterOn");
    if (!v) return NO;              // 默认关闭，安全第一
    return [v boolValue];
}

static NSArray *ACWhiteList(void) {
    id v = ACGetPref(@"whiteList");
    if ([v isKindOfClass:[NSArray class]]) return v;
    return @[];
}

static NSArray *ACRules(void) {
    id v = ACGetPref(@"rules");
    if ([v isKindOfClass:[NSArray class]]) return v;
    return @[];
}

// 只在白名单 App 内运行
static BOOL ACIsTargetApp(void) {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if (bid.length == 0) return NO;
    for (id item in ACWhiteList()) {
        if ([item isKindOfClass:[NSString class]] && [item isEqualToString:bid]) return YES;
    }
    return NO;
}

static BOOL ACShouldRun(void) {
    return ACMasterOn() && ACIsTargetApp();
}

// ---------------------------------------------------------------------------
// 日志：同时写偏好域（设置面板读取）和文件（Filza 直接查看）
// ---------------------------------------------------------------------------
static NSString *ACTimestamp(void) {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"MM-dd HH:mm:ss";
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    return [fmt stringFromDate:[NSDate date]];
}

static void ACLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", ACTimestamp(), msg];
    NSLog(@"[AlertClick] %@", msg);

    // 1) 写偏好域（设置面板日志页读这个）
    NSString *old = ACGetPref(ACLogKey);
    NSMutableString *log = old ? [old mutableCopy] : [NSMutableString string];
    [log appendString:line];
    if (log.length > 60000) {
        // 只保留最近部分，避免 plist 过大
        NSRange r = [log rangeOfString:@"\n" options:NSBackwardsSearch range:NSMakeRange(log.length - 30000, 30000)];
        NSUInteger cut = (r.location == NSNotFound) ? (log.length - 30000) : r.location;
        log = [[log substringFromIndex:cut] mutableCopy];
    }
    ACSetPref(ACLogKey, log);

    // 2) 写文件（Preferences 无沙盒，能写；第三方 App 写失败也不影响主流程）
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:ACLogFile]) [fm createFileAtPath:ACLogFile contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:ACLogFile];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { /* 文件写失败忽略 */ }
}

// ---------------------------------------------------------------------------
// 规则工具
// ---------------------------------------------------------------------------
static BOOL ACMatchText(NSString *text, NSString *pattern) {
    // pattern 为空视为"不约束"；否则子串匹配
    if (pattern.length == 0) return YES;
    if (text.length == 0) return NO;
    return [text rangeOfString:pattern].location != NSNotFound;
}

static NSInteger ACRuleMode(NSDictionary *rule) {
    id m = rule[@"mode"];
    if (!m) return 2;               // 缺省自动
    NSInteger v = [m integerValue];
    return (v == 0 || v == 1) ? v : 2;
}

static NSTimeInterval ACRuleDelay(NSDictionary *rule) {
    id d = rule[@"delay"];
    if (!d) return 0.5;
    double v = [d doubleValue];
    if (v < 0.3) v = 0.3;
    if (v > 1.5) v = 1.5;
    return v;
}

static BOOL ACRuleEnabled(NSDictionary *rule) {
    id e = rule[@"enabled"];
    if (!e) return YES;
    return [e boolValue];
}

static NSString *ACRuleName(NSDictionary *rule) {
    NSString *n = rule[@"name"];
    return (n.length) ? n : @"(未命名规则)";
}

// ---------------------------------------------------------------------------
// 点击目标按钮：用关联对象防重复点击
// ---------------------------------------------------------------------------
static char ACDidHandleKey;

static void ACClickAlertAction(UIAlertController *alert, NSString *targetText, NSDictionary *rule) {
    if (objc_getAssociatedObject(alert, &ACDidHandleKey)) return;
    NSArray<UIAlertAction *> *actions = alert.actions;
    for (UIAlertAction *a in actions) {
        NSString *title = a.title ?: @"";
        if (ACMatchText(title, targetText)) {
            objc_setAssociatedObject(alert, &ACDidHandleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            NSTimeInterval delay = ACRuleDelay(rule);
            ACLog(@"命中 alert action='%@' 规则='%@' 延时=%.2fs -> 点击", title, ACRuleName(rule), delay);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                // 触发按钮 handler：调用私有 _handler block
                void (^handler)(UIAlertAction *) = nil;
                @try { handler = [a valueForKey:@"_handler"]; } @catch (NSException *e) { }
                if (handler) {
                    @try {
                        handler(a);
                        ACLog(@"点击结果=成功(action handler) action='%@'", title);
                    } @catch (NSException *ex) {
                        // 私有 _handler 签名若在系统更新后变化，直接调用可能抛异常；
                        // 这里兜住，绝不让异常冒到主线程导致 App 闪退。
                        ACLog(@"点击结果=handler异常(%@) -> 降级关闭 action='%@'", ex.reason ?: @"?", title);
                        @try { [alert dismissViewControllerAnimated:YES completion:nil]; } @catch (NSException *ignored) { }
                    }
                } else {
                    @try { [alert dismissViewControllerAnimated:YES completion:nil]; } @catch (NSException *ignored) { }
                    ACLog(@"点击结果=降级关闭弹窗(未取到 handler) action='%@'", title);
                }
            });
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// UI 遍历兜底：同时找到特征文字 + 目标按钮文字才点击
// ---------------------------------------------------------------------------
static NSString *ACTextOfView(UIView *v) {
    NSMutableString *s = [NSMutableString string];
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        if (l.text.length) [s appendFormat:@" %@", l.text];
        if (l.attributedText.string.length) [s appendFormat:@" %@", l.attributedText.string];
    } else if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        if (b.currentTitle.length) [s appendFormat:@" %@", b.currentTitle];
        if (b.currentAttributedTitle.string.length) [s appendFormat:@" %@", b.currentAttributedTitle.string];
    } else if ([v isKindOfClass:[UITextView class]]) {
        UITextView *t = (UITextView *)v;
        if (t.text.length) [s appendFormat:@" %@", t.text];
    } else if ([v isKindOfClass:[UITextField class]]) {
        UITextField *t = (UITextField *)v;
        if (t.text.length) [s appendFormat:@" %@", t.text];
    }
    if (v.accessibilityLabel.length) [s appendFormat:@" %@", v.accessibilityLabel];
    return s;
}

// 遍历到的文字（用于日志抓取，帮助补充规则）
static void ACCollectTexts(UIView *v, NSMutableString *out, NSInteger depth, NSInteger *nodes) {
    if (!v || depth > 14 || *nodes > 500) return;
    (*nodes)++;
    NSString *t = ACTextOfView(v);
    if (t.length && out.length < 800) [out appendFormat:@"%@ |", t];
    for (UIView *sub in [v subviews]) ACCollectTexts(sub, out, depth + 1, nodes);
}

static BOOL ACRuleMatchInViewTree(UIView *root, NSDictionary *rule, UIButton **btnOut, NSString **textsOut) {
    NSString *feature = rule[@"featureText"] ?: @"";
    NSString *target  = rule[@"targetButton"] ?: @"";
    if (feature.length == 0) return NO;   // 没有特征文字不做 UI 遍历（避免误伤）
    BOOL hasFeature = NO;
    UIButton *hitButton = nil;
    NSMutableString *allText = [NSMutableString string];
    NSInteger nodes = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v || nodes++ > 500) continue;
        NSString *t = ACTextOfView(v);
        if (t.length && allText.length < 800) [allText appendFormat:@"%@ |", t];
        // 特征文字命中
        if (!hasFeature && ACMatchText(t, feature)) hasFeature = YES;
        // 目标按钮命中（按钮文字匹配）
        if ([v isKindOfClass:[UIButton class]] && !hitButton) {
            UIButton *b = (UIButton *)v;
            NSString *bt = [NSString stringWithFormat:@"%@ %@", b.currentTitle ?: @"", b.currentAttributedTitle.string ?: @""];
            if (ACMatchText(bt, target)) hitButton = b;
        }
        [stack addObjectsFromArray:[v subviews]];
    }
    if (textsOut) *textsOut = [allText copy];
    // 关键：必须"特征文字"+"目标按钮"同时命中，否则一律不点，杜绝误关评论区
    if (hasFeature && hitButton) { if (btnOut) *btnOut = hitButton; return YES; }
    return NO;
}

static void ACScanWindowsForRule(NSDictionary *rule) {
    if (!ACShouldRun() || !ACRuleEnabled(rule)) return;
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray *windows = [app windows];
#pragma clang diagnostic pop
    for (UIWindow *w in windows) {
        if ([w isHidden]) continue;
        UIButton *btn = nil;
        NSString *texts = nil;
        if (ACRuleMatchInViewTree(w, rule, &btn, &texts)) {
            if (objc_getAssociatedObject(btn, &ACDidHandleKey)) return;
            objc_setAssociatedObject(btn, &ACDidHandleKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ACLog(@"UI遍历命中 规则='%@' 特征='%@' 按钮='%@' 文字=[%@]",
                  ACRuleName(rule), rule[@"featureText"] ?: @"", rule[@"targetButton"] ?: @"",
                  texts.length > 400 ? [texts substringToIndex:400] : (texts ?: @""));
            NSTimeInterval delay = ACRuleDelay(rule);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                    ACLog(@"点击结果=成功(UI按钮) 规则='%@' 延时=%.2fs", ACRuleName(rule), delay);
                } @catch (NSException *ex) {
                    ACLog(@"点击结果=UI按钮异常(%@) 规则='%@'", ex.reason ?: @"?", ACRuleName(rule));
                }
            });
            return;
        } else if (texts && texts.length) {
            ACLog(@"UI遍历未命中 规则='%@' 抓取文字=[%@]", ACRuleName(rule),
                  texts.length > 400 ? [texts substringToIndex:400] : texts);
        }
    }
}

// 自动模式的兜底：Alert 没命中时，对各规则做一次 UI 遍历
static void ACFallbackScanAllRules(void) {
    for (NSDictionary *rule in ACRules()) {
        if (![rule isKindOfClass:[NSDictionary class]]) continue;
        if (!ACRuleEnabled(rule)) continue;
        NSInteger mode = ACRuleMode(rule);
        if (mode == 1 || mode == 2) ACScanWindowsForRule(rule);
    }
}

// ---------------------------------------------------------------------------
// 初始化：内置默认示例规则（仅首次）
// ---------------------------------------------------------------------------
static void ACEnsureDefaults(void) {
    if (ACGetPref(@"initialized")) return;
    NSDictionary *demo = @{
        @"name":        @"示例规则（请按弹窗修改）",
        @"enabled":     @YES,
        @"alertTitle":  @"",
        @"alertMessage":@"",
        @"featureText": @"替换为弹窗独有文字",
        @"targetButton":@"取消",
        @"delay":       @0.5,
        @"mode":        @2
    };
    ACSetPref(@"rules", @[demo]);
    ACSetPref(@"whiteList", @[]);
    ACSetPref(@"masterOn", @NO);
    ACSetPref(@"initialized", @YES);
}

// ---------------------------------------------------------------------------
// Hooks
// ---------------------------------------------------------------------------

// 标准 Alert：UIAlertController
%hook UIAlertController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!ACShouldRun()) return;

    NSString *title = self.title ?: @"";
    NSString *message = self.message ?: @"";
    ACLog(@"捕获 UIAlertController title='%@' message='%@'", title, message);

    BOOL matchedByAlert = NO;
    for (NSDictionary *rule in ACRules()) {
        if (![rule isKindOfClass:[NSDictionary class]]) continue;
        if (!ACRuleEnabled(rule)) continue;
        NSInteger mode = ACRuleMode(rule);
        if (mode != 0 && mode != 2) continue;   // 仅UI遍历模式跳过标准匹配
        NSString *rt = rule[@"alertTitle"] ?: @"";
        NSString *rm = rule[@"alertMessage"] ?: @"";
        // 标题和消息都为空 -> 不作为标准匹配条件（避免泛滥命中）
        if (rt.length == 0 && rm.length == 0) continue;
        if (ACMatchText(title, rt) && ACMatchText(message, rm)) {
            matchedByAlert = YES;
            ACClickAlertAction(self, rule[@"targetButton"] ?: @"", rule);
            break;
        }
    }

    // 自动模式：标准 Alert 未命中 -> UI 遍历兜底
    if (!matchedByAlert) {
        ACLog(@"标准Alert未命中 -> 自动模式 UI遍历兜底");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ACFallbackScanAllRules();
        });
    }
}

%end

// UI 遍历兜底也挂一个 viewDidAppear 触发点（针对自定义弹窗，非标准 Alert）
%hook UIViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!ACShouldRun()) return;
    if ([self isKindOfClass:[UIAlertController class]]) return;  // Alert 走上面
    // 延迟扫描：等弹窗视图层级挂载完成
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (ACShouldRun()) ACFallbackScanAllRules();
    });
}

%end

%ctor {
    // 默认规则只在首次写入（initialized 标记），任何进程执行都安全、无副作用。
    ACEnsureDefaults();

    // ★ 安全门（防白苹果/黑屏/Sileo 崩溃）：
    // 只给「用户白名单里的 App」安装 hook。SpringBoard、Sileo、Preferences
    // 以及其它所有非白名单进程直接返回 —— 连 hook 都不安装，
    // 从根本上杜绝 tweak 影响系统关键进程。
    // 加入白名单后需重启该 App 才会安装 hook（tweak 常规行为）。
    if (!ACIsTargetApp()) return;

    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"?";
    ACLog(@"BOOT AlertClick bundle=%@", bid);
    %init;
}
