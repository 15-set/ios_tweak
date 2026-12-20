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
- (void)addYouTubeNeedVPN;
- (void)connectSelected;
- (void)disconnectSelected;
- (void)resetAll;
- (void)respringNow;
- (void)refreshAppList;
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

- (UIViewController *)listControllerForClass:(Class)cls key:(NSString *)key {
    UIViewController *controller = [[cls alloc] init];
    if ([controller respondsToSelector:@selector(setPrefKey:)])
        [controller setValue:key forKey:@"prefKey"];
    return controller;
}

- (void)openNeedList {
    UIViewController *controller = [self listControllerForClass:NSClassFromString(@"AVAppListController") key:@"needVPNApps"];
    if (controller) [self pushController:controller];
    else [self showMessage:@"列表控制器未加载"];
}

- (void)openNoNeedList {
    UIViewController *controller = [self listControllerForClass:NSClassFromString(@"AVAppListController") key:@"noNeedVPNApps"];
    if (controller) [self pushController:controller];
    else [self showMessage:@"列表控制器未加载"];
}

- (void)refreshAppList {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.refreshapps"), NULL, NULL, true);
    [self showMessage:@"已请求刷新 App 列表，返回桌面几秒后再进入即可看到。"];
}

- (void)connectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.connect"), NULL, NULL, true);
    [self showMessage:@"已发送连接请求"];
}

- (void)disconnectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.disconnect"), NULL, NULL, true);
    [self showMessage:@"已发送断开请求"];
}

- (void)scanForegroundNow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.scan"), NULL, NULL, true);
    [self showMessage:@"已请求扫描一次前台 App。"];
}

- (void)addYouTubeNeedVPN {
    NSString *key = @"needVPNApps";
    NSString *youtube = @"com.google.ios.youtube";
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *item in [[self stringPreference:key] componentsSeparatedByString:@","]) {
        NSString *trim = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length && ![items containsObject:trim]) [items addObject:trim];
    }
    if (![items containsObject:youtube]) [items addObject:youtube];
    [self setStringPreference:[items componentsJoinedByString:@","] forKey:key];
    [self showMessage:@"已加入 YouTube（com.google.ios.youtube）"];
}

- (void)resetAll {
    NSArray *keys = @[@"enabled", @"selectedVPN", @"needVPNApps", @"noNeedVPNApps",
                      @"turnOffWhenLocked", @"turnOffOnHome", @"turnOffWhenDeleted",
                      @"holdWhenPlaying", @"turnOnAfterRespring", @"disabledWiFiNetworks"];
    for (NSString *key in keys)
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
    [self reloadSpecifiers];
    [self showMessage:@"已还原全部设置。"];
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
