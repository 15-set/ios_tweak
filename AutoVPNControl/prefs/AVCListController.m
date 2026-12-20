#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>

static NSString * const kAVPrefDomain = @"com.15set.autovpncontrol";

@interface AVCListController : PSListController
- (void)showMessage:(NSString *)message;
- (void)scanForegroundNow;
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
    NSString *notification = specifier.properties[@"PostNotification"];
    if (notification.length)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)notification, NULL, NULL, true);
}

- (void)connectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.connect"), NULL, NULL, true);
    [self showMessage:@"已发送连接请求"];
}

- (void)disconnectSelected {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.disconnect"), NULL, NULL, true);
    [self showMessage:@"已发送断开请求" ];
}

- (void)setListValue:(NSString *)value forKey:(NSString *)key {
    if (!value.length || !key.length) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)value, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
    [self reloadSpecifiers];
}

- (NSString *)stringPreference:(NSString *)key {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVPrefDomain);
    if (!value) return @"";
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return [result isKindOfClass:[NSString class]] ? result : @"";
}

- (void)addLastAppToKey:(NSString *)key {
    NSString *last = [self stringPreference:@"lastForegroundApp"];
    if (!last.length || [last isEqualToString:@"com.apple.Preferences"] || [last isEqualToString:@"com.apple.springboard"]) {
        [self showMessage:@"还没有记录到目标 App。先回桌面打开一次目标 App，再回到这里。"];
        return;
    }
    NSString *old = [self stringPreference:key];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *item in [old componentsSeparatedByString:@","]) {
        NSString *trim = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length && ![items containsObject:trim]) [items addObject:trim];
    }
    if (![items containsObject:last]) [items addObject:last];
    [self setListValue:[items componentsJoinedByString:@","] forKey:key];
    [self showMessage:[NSString stringWithFormat:@"已加入 %@\n%@", key, last]];
}

- (void)scanForegroundNow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.15set.autovpncontrol.scan"), NULL, NULL, true);
    [self showMessage:@"已请求扫描一次前台 App，请稍后查看日志里的 foreground-scan / manual-scan。"];
}

- (void)addYouTubeNeedVPN {
    NSString *key = @"needVPNApps";
    NSString *youtube = @"com.google.ios.youtube";
    NSString *old = [self stringPreference:key];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *item in [old componentsSeparatedByString:@","]) {
        NSString *trim = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length && ![items containsObject:trim]) [items addObject:trim];
    }
    if (![items containsObject:youtube]) [items addObject:youtube];
    [self setListValue:[items componentsJoinedByString:@","] forKey:key];
    [self showMessage:@"已加入 YouTube（com.google.ios.youtube）"];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AutoVPN Control" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
