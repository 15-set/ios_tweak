#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>

static NSString * const kAVPrefDomain = @"com.15set.autovpncontrol";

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
- (id)readPreferenceObject:(NSString *)key;
- (NSString *)effectiveVPNName;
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

- (NSString *)effectiveVPNName {
    id autoValue = [self readPreferenceObject:@"autoMatchRecentVPN"];
    BOOL autoMatch = autoValue ? [autoValue boolValue] : YES;
    if (autoMatch) {
        NSString *recent = [self stringPreference:@"lastConnectedVPN"];
        if (recent.length) return recent;
    }
    NSString *selected = [self stringPreference:@"selectedVPN"];
    return selected.length ? selected : @"LightXtreme VPN";
}

- (id)readPreferenceObject:(NSString *)key {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVPrefDomain);
    if (!value) return nil;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
    PSSpecifier *vpnSpec = [self specifierForID:@"vpnSelection"];
    if (vpnSpec) {
        NSString *selected = [self effectiveVPNName];
        [vpnSpec setProperty:[NSString stringWithFormat:@"选择 VPN（当前：%@）", selected] forKey:@"label"];
        [self reloadSpecifier:vpnSpec animated:NO];
    }
    for (NSString *identifier in @[@"statusRow", @"ssidRow"]) {
        PSSpecifier *spec = [self specifierForID:identifier];
        if (spec) [self reloadSpecifier:spec animated:NO];
    }
}

- (PSSpecifier *)specifierForID:(NSString *)identifier {
    for (PSSpecifier *spec in [self specifiers]) {
        if ([[spec propertyForKey:@"id"] isEqual:identifier]) return spec;
    }
    return nil;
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
    return text.length ? text : @"尚未获取（等待 SpringBoard 上报）";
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
    NSArray *keys = @[@"enabled", @"selectedVPN", @"needVPNApps", @"noNeedVPNApps",
                      @"turnOffWhenLocked", @"turnOffOnHome", @"turnOffWhenDeleted",
                      @"holdWhenPlaying", @"turnOnAfterRespring", @"disabledWiFiNetworks",
                      @"protectManual", @"avoidOtherVPN",
                      @"autoMatchRecentVPN", @"lastConnectedVPN"];
    for (NSString *key in keys)
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
    [self reloadSpecifiers];
    PSSpecifier *vpnSpec = [self specifierForID:@"vpnSelection"];
    if (vpnSpec) {
        [vpnSpec setProperty:[NSString stringWithFormat:@"选择 VPN（当前：%@）", [self effectiveVPNName]] forKey:@"label"];
        [self reloadSpecifier:vpnSpec animated:NO];
    }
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
