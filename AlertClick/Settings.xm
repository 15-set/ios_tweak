// ============================================================================
// 弹窗自动点击 (AlertClick) — 设置面板
// 入口：PreferenceLoader -> detail = ACRootListController (PSViewController 子类)
// UI 全部用 UIKit 自建（UITableViewController），只依赖 PSViewController 类符号，
// 不调用任何 Preferences 私有方法，避免 iOS 15 头文件/符号不确定带来的编译与加载风险。
// 所有配置与 tweak 共享偏好域 com.king.alertclick.prefs（走 cfprefsd，跨进程可见）。
// ============================================================================

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Preferences/PSViewController.h>
#import <objc/runtime.h>

// PSSpecifier 在 PSViewController.h 里未必声明，这里前向声明保证方法签名可编译
@class PSSpecifier;

// 完整接口前置声明（使用在 @implementation 之前，必须含用到的属性）
@interface ACAppsVC : UITableViewController
@property (nonatomic, strong) NSArray *apps;
@end
@interface ACRuleEditVC : UITableViewController
@property (nonatomic, assign) NSInteger ruleIndex;
@property (nonatomic, strong) NSMutableDictionary *rule;
@property (nonatomic, strong) NSArray *fieldKeys;
@property (nonatomic, strong) UISwitch *enabledSwitch;
@property (nonatomic, strong) UISlider *delaySlider;
@property (nonatomic, strong) UILabel *delayLabel;
@property (nonatomic, strong) UISegmentedControl *modeSeg;
@end
@interface ACRulesVC : UITableViewController
@property (nonatomic, strong) NSArray *rules;
@end
@interface ACLogVC : UITableViewController
@property (nonatomic, strong) NSArray *lines;
@end

// 前置声明：文本输入 block 回调分类（实现在文件末尾）
@interface UITextField (ACBlock)
- (void)addEditingChanged:(void (^)(UITextField *))block;
@end

static NSString * const ACPrefsDomain = @"com.king.alertclick.prefs";
static NSString * const ACLogKey      = @"runtimeLog";

// ---------- 偏好读写（CFPreferences，跨进程共享） ----------
static id ACGetPref(NSString *key) {
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)ACPrefsDomain));
}
static void ACSetPref(NSString *key, id value) {
    if (value) CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFTypeRef)value, (__bridge CFStringRef)ACPrefsDomain);
    else CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)ACPrefsDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)ACPrefsDomain);
}
static BOOL ACMasterOn(void) { id v = ACGetPref(@"masterOn"); return v ? [v boolValue] : NO; }
static NSArray *ACWhiteList(void) { id v = ACGetPref(@"whiteList"); return [v isKindOfClass:[NSArray class]] ? v : @[]; }
static NSArray *ACRules(void) { id v = ACGetPref(@"rules"); return [v isKindOfClass:[NSArray class]] ? v : @[]; }
static NSString *ACModeName(NSInteger m) {
    if (m == 0) return @"仅标准Alert";
    if (m == 1) return @"仅UI遍历";
    return @"自动(先Alert后遍历)";
}

// 通知 tweak 配置变化（tweak 每次读取偏好，无需常驻缓存；这里仅用于即时刷新日志页）
static void ACNotifyChanged(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.king.alertclick.reload"), NULL, NULL, YES);
}

// ===========================================================================
// 主菜单
// ===========================================================================
@interface ACMainVC : UITableViewController
@property (nonatomic, strong) UISwitch *masterSwitch;
@end

@implementation ACMainVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"弹窗自动点击";
    self.masterSwitch = [[UISwitch alloc] init];
    self.masterSwitch.on = ACMasterOn();
    [self.masterSwitch addTarget:self action:@selector(masterChanged:) forControlEvents:UIControlEventValueChanged];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"cell"];
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"subtitle"];
}

- (void)masterChanged:(UISwitch *)s {
    ACSetPref(@"masterOn", @(s.on));
    ACNotifyChanged();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 4; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    if (sec == 0) return 1;
    if (sec == 1) return 2;   // App 白名单 + 说明
    if (sec == 2) return 1;
    return 1;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    if (sec == 0) return @"总开关";
    if (sec == 1) return @"生效范围（App 白名单）";
    if (sec == 2) return @"规则";
    return @"诊断";
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    if (sec == 0) return @"关闭时全部功能停用。";
    if (sec == 1) return @"只有加入白名单的 App 才会运行插件，其余 App 完全不处理。增删立即生效，无需 respring。";
    if (sec == 2) return @"内置默认示例规则，可编辑/删除/新增；字段全部可编辑。";
    if (sec == 3) return @"日志输出 bundleID、弹窗信息、遍历文字、命中状态、点击结果，可抓取弹窗文字补规则。";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    BOOL needSub = (ip.section == 1 && ip.row == 0) || (ip.section == 2);
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:(needSub ? @"subtitle" : @"cell") forIndexPath:ip];
    // 用 subtitle 复用池时系统无法改 style，为保证 detailTextLabel 存在，改为按 style 现场创建
    if (needSub) {
        c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    }
    c.textLabel.text = nil; c.detailTextLabel.text = nil; c.accessoryType = UITableViewCellAccessoryNone; c.accessoryView = nil;
    c.textLabel.numberOfLines = 1; c.textLabel.font = [UIFont systemFontOfSize:16];
    if (ip.section == 0) {
        c.textLabel.text = @"启用弹窗自动点击";
        c.accessoryView = self.masterSwitch;
    } else if (ip.section == 1) {
        if (ip.row == 0) {
            c.textLabel.text = @"App Bundle ID";
            c.detailTextLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)ACWhiteList().count];
            c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else {
            c.textLabel.text = [NSString stringWithFormat:@"已加：%@", [ACWhiteList() componentsJoinedByString:@", "]];
            c.textLabel.numberOfLines = 0;
            c.textLabel.font = [UIFont systemFontOfSize:12];
            c.selectionStyle = UITableViewCellSelectionStyleNone;
        }
    } else if (ip.section == 2) {
        c.textLabel.text = @"规则列表";
        c.detailTextLabel.text = [NSString stringWithFormat:@"%lu 条", (unsigned long)ACRules().count];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        c.textLabel.text = @"查看日志";
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }
    if (!c.detailTextLabel.text) c.detailTextLabel.text = nil;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 1 && ip.row == 0) {
        [self.navigationController pushViewController:[[ACAppsVC alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
    } else if (ip.section == 2) {
        [self.navigationController pushViewController:[[ACRulesVC alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
    } else if (ip.section == 3) {
        [self.navigationController pushViewController:[[ACLogVC alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
    }
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; self.masterSwitch.on = ACMasterOn(); [self.tableView reloadData]; }
@end

// ===========================================================================
// App 白名单编辑
// ===========================================================================
@implementation ACAppsVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"App 白名单";
    self.apps = ACWhiteList();
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"cell"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addApp)];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; self.apps = ACWhiteList(); [self.tableView reloadData]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return self.apps.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"cell" forIndexPath:ip];
    c.textLabel.text = self.apps[ip.row];
    c.textLabel.font = [UIFont systemFontOfSize:14];
    return c;
}
- (void)addApp {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"添加 App Bundle ID"
                                                                message:@"例如 com.google.ios.youtube"
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"com.example.app";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) w = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *bid = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (bid.length == 0) return;
        NSMutableArray *l = [ACWhiteList() mutableCopy];
        if (![l containsObject:bid]) [l addObject:bid];
        ACSetPref(@"whiteList", l); ACNotifyChanged();
        w.apps = ACWhiteList(); [w.tableView reloadData];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip { return YES; }
- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)s forRowAtIndexPath:(NSIndexPath *)ip {
    if (s == UITableViewCellEditingStyleDelete) {
        NSMutableArray *l = [ACWhiteList() mutableCopy];
        if (ip.row < l.count) [l removeObjectAtIndex:ip.row];
        ACSetPref(@"whiteList", l); ACNotifyChanged();
        self.apps = ACWhiteList();
        [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}
@end

// ===========================================================================
// 规则列表
// ===========================================================================
@implementation ACRulesVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"规则列表";
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"cell"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addRule)];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; self.rules = ACRules(); [self.tableView reloadData]; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return self.rules.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    // 用 subtitle 样式现场创建，保证 detailTextLabel 存在（默认样式下为 nil，副标题不显示）
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSDictionary *r = self.rules[ip.row];
    c.textLabel.text = r[@"name"] ?: @"(未命名)";
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@ | 按钮:%@", ACModeName([r[@"mode"] integerValue]), r[@"targetButton"] ?: @"-"];
    c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return c;
}
- (void)addRule {
    NSMutableArray *rs = [ACRules() mutableCopy];
    [rs addObject:@{ @"name": @"新规则", @"enabled": @YES, @"alertTitle": @"", @"alertMessage": @"",
                     @"featureText": @"", @"targetButton": @"取消", @"delay": @0.5, @"mode": @2 }];
    ACSetPref(@"rules", rs); ACNotifyChanged();
    self.rules = ACRules(); [self.tableView reloadData];
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    ACRuleEditVC *e = [[ACRuleEditVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
    e.ruleIndex = ip.row;
    [self.navigationController pushViewController:e animated:YES];
}
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip { return YES; }
- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)s forRowAtIndexPath:(NSIndexPath *)ip {
    if (s == UITableViewCellEditingStyleDelete) {
        NSMutableArray *rs = [ACRules() mutableCopy];
        if (ip.row < rs.count) [rs removeObjectAtIndex:ip.row];
        ACSetPref(@"rules", rs); ACNotifyChanged();
        self.rules = ACRules();
        [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}
@end

// ===========================================================================
// 规则编辑（全部字段）
// ===========================================================================
@implementation ACRuleEditVC

- (void)viewDidLoad {
    [super viewDidLoad];
    NSArray *rules = ACRules();
    NSDictionary *src = (self.ruleIndex < rules.count) ? rules[self.ruleIndex] : @{};
    self.rule = [src mutableCopy] ?: [NSMutableDictionary dictionary];
    self.fieldKeys = @[@"name", @"alertTitle", @"alertMessage", @"featureText", @"targetButton"];
    self.title = self.rule[@"name"] ?: @"编辑规则";

    self.enabledSwitch = [[UISwitch alloc] init];
    self.enabledSwitch.on = [self.rule[@"enabled"] boolValue];
    [self.enabledSwitch addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];

    double d = [self.rule[@"delay"] doubleValue]; if (d < 0.3) d = 0.5; if (d > 1.5) d = 1.5;
    self.delaySlider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 180, 30)];
    self.delaySlider.minimumValue = 0.3; self.delaySlider.maximumValue = 1.5; self.delaySlider.value = d;
    self.delayLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 46, 30)];
    self.delayLabel.text = [NSString stringWithFormat:@"%.2fs", d];
    self.delayLabel.font = [UIFont systemFontOfSize:13];
    self.delayLabel.textAlignment = NSTextAlignmentRight;
    [self.delaySlider addTarget:self action:@selector(delayChanged:) forControlEvents:UIControlEventValueChanged];

    self.modeSeg = [[UISegmentedControl alloc] initWithItems:@[@"仅Alert", @"仅遍历", @"自动"]];
    self.modeSeg.selectedSegmentIndex = [self.rule[@"mode"] integerValue];
    [self.modeSeg addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
}

- (void)save {
    NSMutableArray *rs = [ACRules() mutableCopy];
    if (self.ruleIndex < rs.count) { rs[self.ruleIndex] = self.rule; ACSetPref(@"rules", rs); ACNotifyChanged(); }
}
- (void)enabledChanged:(UISwitch *)s { self.rule[@"enabled"] = @(s.on); [self save]; }
- (void)delayChanged:(UISlider *)s { self.rule[@"delay"] = @(s.value); self.delayLabel.text = [NSString stringWithFormat:@"%.2fs", s.value]; [self save]; }
- (void)modeChanged:(UISegmentedControl *)s { self.rule[@"mode"] = @(s.selectedSegmentIndex); [self save]; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 4; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    if (sec == 0) return 2;      // 名称 + 开关
    if (sec == 1) return 2;      // alertTitle, alertMessage
    if (sec == 2) return 2;      // featureText, targetButton
    return 2;                    // delay, mode
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    if (sec == 0) return @"基本信息";
    if (sec == 1) return @"标准 Alert 匹配（仅Alert/自动模式）";
    if (sec == 2) return @"UI 遍历兜底（仅遍历/自动模式，需同时命中特征文字与按钮文字）";
    return @"点击设置";
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    if (sec == 1) return @"标题与消息为子串匹配；都留空则不参与标准匹配。";
    if (sec == 2) return @"SwiftUI / 网页(WKWebView)弹窗可能遍历不到，属正常限制。";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 0 && ip.row == 1) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.text = @"启用此规则"; c.accessoryView = self.enabledSwitch; c.selectionStyle = UITableViewCellSelectionStyleNone;
        return c;
    }
    if (ip.section == 3 && ip.row == 0) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.text = @"延时"; c.selectionStyle = UITableViewCellSelectionStyleNone;
        // 右附件：滑块 + 秒数标签（每次重建 cell，重新挂到当前 accessoryView）
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 230, 30)];
        self.delaySlider.frame = CGRectMake(0, 0, 175, 30);
        self.delayLabel.frame = CGRectMake(180, 0, 48, 30);
        self.delayLabel.text = [NSString stringWithFormat:@"%.2fs", self.delaySlider.value];
        [box addSubview:self.delaySlider];
        [box addSubview:self.delayLabel];
        c.accessoryView = box;
        return c;
    }
    if (ip.section == 3 && ip.row == 1) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        c.textLabel.text = @"匹配模式"; c.selectionStyle = UITableViewCellSelectionStyleNone;
        self.modeSeg.frame = CGRectMake(0, 0, 220, 30);
        c.accessoryView = self.modeSeg;
        return c;
    }
    // text field 行：section0row0=name(0) / section1=alertTitle,alertMessage(1,2) / section2=featureText,targetButton(3,4)
    NSInteger idx = (ip.section == 0) ? 0 : (ip.section == 1 ? (1 + ip.row) : (3 + ip.row));
    NSString *key = self.fieldKeys[idx];
    NSString *label = @[@"规则名称", @"Alert 标题", @"Alert 消息内容", @"特征文字", @"目标按钮文字"][idx];
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UITextField *tf = [[UITextField alloc] initWithFrame:CGRectMake(120, 8, tv.frame.size.width - 140, 28)];
    tf.text = self.rule[key] ?: @"";
    tf.placeholder = label;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.returnKeyType = UIReturnKeyDone;
    tf.adjustsFontSizeToFitWidth = YES;
    tf.tag = idx;
    __weak typeof(self) w = self;
    [tf addEditingChanged:^(UITextField *t) { w.rule[w.fieldKeys[t.tag]] = t.text ?: @""; [w save]; }];
    [c.contentView addSubview:tf];
    c.textLabel.text = label;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}
@end

// UITextField 的 block 回调辅助（用关联对象，避免子类）
@implementation UITextField (ACBlock)
static char kACTextKey;
- (void)addEditingChanged:(void (^)(UITextField *))block {
    objc_setAssociatedObject(self, &kACTextKey, block, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self addTarget:self action:@selector(ac_textChanged:) forControlEvents:UIControlEventEditingChanged];
    objc_setAssociatedObject(self, &kACTextKey, block, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
- (void)ac_textChanged:(UITextField *)tf {
    void (^b)(UITextField *) = objc_getAssociatedObject(self, &kACTextKey);
    if (b) b(self);
}
@end

// ===========================================================================
// 日志页
// ===========================================================================
@implementation ACLogVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"诊断日志";
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"cell"];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refresh)];
    [self refresh];
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refresh]; }
- (void)refresh {
    NSString *log = ACGetPref(ACLogKey);
    if (!log.length) log = @"(暂无日志。打开白名单 App 并触发弹窗后，这里会显示 bundleID / 弹窗信息 / 遍历文字 / 命中状态 / 点击结果。)";
    NSArray *all = [log componentsSeparatedByString:@"\n"];
    NSMutableArray *a = [NSMutableArray array];
    NSInteger c = 0;
    for (NSString *l in all) { if (c++ > 300) break; [a addObject:l]; }
    self.lines = a;
    [self.tableView reloadData];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return self.lines.count; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"cell" forIndexPath:ip];
    c.textLabel.text = self.lines[ip.row];
    c.textLabel.font = [UIFont systemFontOfSize:11];
    c.textLabel.numberOfLines = 0;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    NSString *t = self.lines[ip.row];
    CGSize s = [t boundingRectWithSize:CGSizeMake(tv.frame.size.width - 32, CGFLOAT_MAX)
                              options:NSStringDrawingUsesLineFragmentOrigin
                           attributes:@{NSFontAttributeName:[UIFont systemFontOfSize:11]} context:nil].size;
    return MAX(28, s.height + 12);
}
@end

// ===========================================================================
// 根控制器：PreferenceLoader 的 detail 类（isController=true）
//
// v1.0.3 修复「点进去就闪退」：
//   1) 实现 initWithSpecifier: / setSpecifier:。PreferenceLoader 加载面板时
//      会调用 initWithSpecifier:，旧版没有实现 → unrecognized selector → 崩溃。
//   2) 不再创建嵌套 UINavigationController。PreferenceLoader 本身已经把本控制器
//      放进设置 App 的导航栈，再嵌一层导航控制器会造成 view 层级冲突崩溃。
//      现在只用普通容器 view + 子控制器，子页面直接复用设置 App 的导航栈。
//   3) 所有步骤加 @try/@catch，任何异常都不让设置 App 崩溃（最多显示错误文字）。
// ===========================================================================
@interface ACRootListController : PSViewController
@property (nonatomic, strong) ACMainVC *mainVC;
@end
@implementation ACRootListController

// PreferenceLoader 的标准入口：只调 [super init]，不假设父类实现了 initWithSpecifier:
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier {
    self = [super init];
    return self;
}
// 部分 PreferenceLoader 版本用 setter 注入 specifier，这里安全接住
- (void)setSpecifier:(PSSpecifier *)specifier { }

- (void)loadView {
    // 普通容器 view；绝不再把 self.view 设成 UINavigationController.view
    UIView *v = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    v.backgroundColor = [UIColor systemGroupedBackgroundColor];
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.view = v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.title = @"弹窗自动点击";
    @try {
        ACMainVC *main = [[ACMainVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
        self.mainVC = main;
        [self addChildViewController:main];
        main.view.frame = self.view.bounds;
        main.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.view addSubview:main.view];
        [main didMoveToParentViewController:self];
    } @catch (NSException *e) {
        // 兜底：任何异常都不让设置 App 崩溃，显示可读错误
        UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(16, 60, [UIScreen mainScreen].bounds.size.width - 32, 120)];
        l.text = [NSString stringWithFormat:@"面板加载异常：%@", e.reason ?: @"未知错误"];
        l.numberOfLines = 0; l.textColor = [UIColor redColor];
        [self.view addSubview:l];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.mainVC) self.mainVC.view.frame = self.view.bounds;
}

@end
