#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>

static NSString * const kAVPrefDomain = @"com.15set.autovpncontrol";
static NSString * const kAVUIRefreshNotification = @"com.15set.autovpncontrol.ui.refresh";

@interface AVCListController : PSListController
- (void)showMessage:(NSString *)message;
- (void)scanForegroundNow;
- (void)openNeedList;
- (void)openNoNeedList;
- (void)openVPNList;
- (void)openLog;
- (void)connectSelected;
- (void)disconnectSelected;
- (void)resetAll;
- (void)respringNow;
- (void)refreshAppList;
- (id)readStatus:(PSSpecifier *)specifier;
- (id)readSSID:(PSSpecifier *)specifier;
@end

@implementation AVCListController

- (NSArray *)specifiers {
    NSArray *specifiers = [self valueForKey:@"_specifiers"];
    if (!specifiers) {
        specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self] ?: @[];
        [self setValue:specifiers forKey:@"_specifiers"];
    }
    return specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    /* 0.4.22: 二级菜单返回时父控制器的 viewWillAppear 不触发，改由子控制器消失通知刷新状态行。 */
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(avRefreshVisibleRows)
                                                 name:kAVUIRefreshNotification
                                               object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)avRefreshVisibleRows {
    if (!self.isViewLoaded || !self.view.window) return;
    for (NSString *identifier in @[@"statusRow", @"ssidRow", @"autoMatchRow"]) {
        PSSpecifier *spec = [self specifierForID:identifier];
        if (spec) [self reloadSpecifier:spec animated:NO];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
    [self avRefreshVisibleRows];
}

- (PSSpecifier *)specifierForID:(NSString *)identifier {
    for (PSSpecifier *spec in [self specifiers]) {
        if ([[spec propertyForKey:@"id"] isEqual:identifier]) return spec;
    }
    return nil;
}

/* 0.4.21: 「当前 VPN 状态」改成两行完整显示——上行为标题，下行为正在连接的 VPN，
   允许自动换行，避免 PSTitleValueCell 右侧 detailTextLabel 单行截断。 */
- (BOOL)avIsStatusRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *spec = [self specifierAtIndexPath:indexPath];
    return [[spec propertyForKey:@"id"] isEqualToString:@"statusRow"];
}

- (NSAttributedString *)avStatusAttributedText {
    NSString *title = @"当前 VPN 状态";
    NSString *body = [self readStatus:nil];
    NSMutableAttributedString *attributed = [[NSMutableAttributedString alloc]
        initWithString:[NSString stringWithFormat:@"%@\n%@", title, body]];
    [attributed addAttributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:16],
                                NSForegroundColorAttributeName: [UIColor labelColor]}
                        range:NSMakeRange(0, title.length)];
    [attributed addAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:14],
                                NSForegroundColorAttributeName: [UIColor secondaryLabelColor]}
                        range:NSMakeRange(title.length + 1, body.length)];
    return attributed;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    if (![self avIsStatusRowAtIndexPath:indexPath]) return cell;
    cell.textLabel.attributedText = [self avStatusAttributedText];
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.lineBreakMode = NSLineBreakByWordWrapping;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.hidden = YES;
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (![self avIsStatusRowAtIndexPath:indexPath]) {
        return [super tableView:tableView heightForRowAtIndexPath:indexPath];
    }
    CGFloat width = MAX(CGRectGetWidth(tableView.bounds) - 40.0, 120.0);
    CGRect rect = [[self avStatusAttributedText] boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                                             options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                             context:nil];
    return ceil(rect.size.height) + 22.0;
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (![self avIsStatusRowAtIndexPath:indexPath]) return;
    cell.textLabel.attributedText = [self avStatusAttributedText];
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.lineBreakMode = NSLineBreakByWordWrapping;
    cell.detailTextLabel.text = nil;
    cell.detailTextLabel.hidden = YES;
    cell.textLabel.frame = CGRectMake(16.0, 8.0, MAX(CGRectGetWidth(tableView.bounds) - 32.0, 120.0),
                                      MAX(CGRectGetHeight(cell.contentView.bounds) - 16.0, 44.0));
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"];
    id fallback = specifier.properties[@"default"];
    if (!key) return fallback;
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVPrefDomain);
    if (!value) return fallback;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result ?: fallback;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"];
    if (!key || !value) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
    if ([key isEqualToString:@"enabled"]) CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.rulechange"), NULL, NULL, true);
}

- (NSString *)stringPreference:(NSString *)key {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVPrefDomain);
    if (!value) return @"";
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return [result isKindOfClass:[NSString class]] ? result : @"";
}

- (void)setStringPreference:(NSString *)value forKey:(NSString *)key {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)(value ?: @""), (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
}

- (id)readStatus:(PSSpecifier *)specifier {
    (void)specifier;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("vpnStatusText"), (__bridge CFStringRef)kAVPrefDomain);
    NSString *text = nil;
    if (value) {
        id result = [(__bridge id)value copy];
        CFRelease(value);
        if ([result isKindOfClass:[NSString class]]) text = result;
    }
    if (text.length) return text;
    NSString *recent = [self stringPreference:@"lastConnectedVPN"];
    if (recent.length) return [NSString stringWithFormat:@"状态未知（最近匹配：%@）", recent];
    return @"尚未获取（等待 SpringBoard 上报）";
}

- (id)readSSID:(PSSpecifier *)specifier {
    (void)specifier;
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("currentSSID"), (__bridge CFStringRef)kAVPrefDomain);
    NSString *text = nil;
    if (value) {
        id result = [(__bridge id)value copy];
        CFRelease(value);
        if ([result isKindOfClass:[NSString class]]) text = result;
    }
    return text.length ? text : @"未获取";
}

- (void)openNeedList {
    Class cls = NSClassFromString(@"AVNeedListController");
    if (cls) [self pushController:[[cls alloc] init]];
    else [self showMessage:@"列表控制器未加载"];
}

- (void)openNoNeedList {
    Class cls = NSClassFromString(@"AVNoNeedListController");
    if (cls) [self pushController:[[cls alloc] init]];
    else [self showMessage:@"列表控制器未加载"];
}

- (void)openVPNList {
    Class cls = NSClassFromString(@"AVVPNListController");
    if (cls) {
        UITableViewController *controller = [(UITableViewController *)[cls alloc] initWithStyle:UITableViewStyleGrouped];
        [self pushController:(id)controller];
    } else {
        [self showMessage:@"VPN 列表控制器未加载"];
    }
}

- (void)openLog {
    Class cls = NSClassFromString(@"AVLogViewController");
    if (cls) {
        id controller = [[cls alloc] init];
        [self pushController:controller];
    } else {
        [self showMessage:@"日志控制器未加载"];
    }
}

- (void)refreshAppList {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.refreshapps"), NULL, NULL, true);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.refreshvpns"), NULL, NULL, true);
    [self showMessage:@"已请求刷新 App 与 VPN 列表，返回桌面等待几秒后再进入即可看到。"];
}

- (void)connectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.connect"), NULL, NULL, true);
    [self showMessage:@"已发送连接请求（若已连接或正在连接会跳过）。"];
}

- (void)disconnectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.disconnect"), NULL, NULL, true);
    [self showMessage:@"已发送断开请求。"];
}

- (void)scanForegroundNow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.scan"), NULL, NULL, true);
    [self showMessage:@"已请求扫描一次，结果写入运行日志，可在“查看最近日志”中查看。"];
}

- (void)resetAll {
    NSArray *keys = @[@"enabled", @"needVPNApps", @"noNeedVPNApps",
                      @"turnOffWhenLocked", @"turnOffOnHome", @"turnOffWhenDeleted",
                      @"holdWhenPlaying", @"bufferSeconds", @"turnOnAfterRespring", @"disabledWiFiNetworks",
                      @"protectManual", @"avoidOtherVPN",
                      @"lastConnectedVPN"];
    for (NSString *key in keys)
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.rulechange"), NULL, NULL, true);
    [self reloadSpecifiers];
    [self showMessage:@"已还原全部设置（运行日志、已安装 App 列表和 VPN 列表保留）。"];
}

- (void)respringNow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.respring"), NULL, NULL, true);
    [self showMessage:@"正在注销 SpringBoard…"];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AutoVPN Control" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
