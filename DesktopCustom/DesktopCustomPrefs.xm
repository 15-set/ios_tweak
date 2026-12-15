// DesktopCustomPrefs —— 桌面图标大小/圆角/动画跟随 + 随意摆 控制面板
//
// 全部写设备已真机验证的真相源：
//   com.spark.snowboardprefs:
//     CustomIconSizeEnabled(BOOL) / CustomIconSize(float 0.3-1.5)
//     CustomCornerRadiusEnabled(BOOL) / CustomCornerRadius(float 0-30)
//     ForceCustomCornerRadius(BOOL)
//   com.king.desktopcustom:
//     Enabled(BOOL) / FolderFollow(BOOL) / CornerRadius(float)
//
// 立即生效（关键，避免"调了没反应"）：实现 PreferenceLoader 自定义读写协议
//   -setPreferenceValue:specifier: / -readPreferenceValue:
// 每个滑块/开关一改动就写真相源 + 镜像真实 plist + 双通知 reload，
// 不需要删后台、不需要点额外按钮，选择完立即生效。
//
// 点开空白修复（沿用 FolderCorner 1.0.3 真机验证写法）：
//   继承链 PSViewController:UIViewController -> PSListController:PSViewController
//   specifiers 用 KVC 访问真机私有 _specifiers，绝不自定义 ivar。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

@class PSSpecifier;

@interface PSViewController : UIViewController
@end
@interface PSListController : PSViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end
@interface PSSpecifier : NSObject
@property (nonatomic, strong) NSDictionary *properties;
- (id)propertyForKey:(NSString *)key;
- (void)setProperty:(id)value forKey:(NSString *)key;
@end

#define SB_DOMAIN   @"com.spark.snowboardprefs"
#define DC_DOMAIN   @"com.king.desktopcustom"

@interface DesktopCustomRootListController : PSListController
@end

@implementation DesktopCustomRootListController

- (NSArray *)specifiers {
    NSArray *s = nil;
    @try { s = [self valueForKey:@"_specifiers"]; } @catch (NSException *e) { s = nil; }
    if (!s) {
        s = [self loadSpecifiersFromPlistName:@"Root" target:self] ?: @[];
        @try { [self setValue:s forKey:@"_specifiers"]; } @catch (NSException *e) {}
    }
    return s;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self dcEnsureEnabled];
}

// ---- 真相源读写（CFPreferences + 真实 plist 回退） ----
- (id)dcReadKey:(NSString *)key domain:(NSString *)domain def:(id)def {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)domain));
    if (v == nil) {
        NSString *rel = [NSString stringWithFormat:@"%@.plist", domain];
        for (NSString *base in @[@"/var/mobile/Library/Preferences",
                                 @"/var/jb/var/mobile/Library/Preferences",
                                 @"/var/root/Library/Preferences"]) {
            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                               [base stringByAppendingPathComponent:rel]];
            if (d && [d objectForKey:key]) { v = [d objectForKey:key]; break; }
        }
    }
    return (v != nil) ? v : def;
}

- (void)dcWriteKey:(NSString *)key domain:(NSString *)domain value:(id)value {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)domain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
    [self dcMirrorPlistForDomain:domain];
}

- (void)dcMirrorPlistForDomain:(NSString *)domain {
    NSString *rel = [NSString stringWithFormat:@"%@.plist", domain];
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           [base stringByAppendingPathComponent:rel]];
        if (d) [merged addEntriesFromDictionary:d];
    }
    NSArray *keys = CFBridgingRelease(CFPreferencesCopyKeyList((__bridge CFStringRef)domain,
                                        kCFPreferencesAnyUser, kCFPreferencesAnyHost));
    for (NSString *k in keys ?: @[]) {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)k,
                                    (__bridge CFStringRef)domain));
        if (v) [merged setObject:v forKey:k];
    }
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSString *p = [base stringByAppendingPathComponent:rel];
        if ([[NSFileManager defaultManager] isWritableFileAtPath:[p stringByDeletingLastPathComponent]] ||
            [[NSFileManager defaultManager] fileExistsAtPath:p]) {
            [merged writeToFile:p atomically:YES];
        }
    }
}

// ---- PreferenceLoader 自定义读写：每个控件改值立即写真相源 + 通知 ----
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSString *domain = [specifier propertyForKey:@"defaults"];
    id def = [specifier propertyForKey:@"default"];
    if (key == nil) return def;
    if (domain == nil) domain = DC_DOMAIN;
    return [self dcReadKey:key domain:domain def:def];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSString *domain = [specifier propertyForKey:@"defaults"];
    if (key == nil) return;
    if (domain == nil) domain = DC_DOMAIN;
    [self dcWriteKey:key domain:domain value:value];

    // 圆角滑块改了 -> 同步我方 CornerRadius，保证补充 tweak 也跟随
    if ([key isEqualToString:@"CustomCornerRadius"] && [domain isEqualToString:SB_DOMAIN]) {
        [self dcWriteKey:@"CornerRadius" domain:DC_DOMAIN value:value];
    }
    // 总开关关 -> 关掉两个引擎开关；开 -> 打开
    if ([key isEqualToString:@"Enabled"] && [domain isEqualToString:DC_DOMAIN]) {
        BOOL on = [value boolValue];
        [self dcWriteKey:@"CustomCornerRadiusEnabled" domain:SB_DOMAIN value:@(on)];
        [self dcWriteKey:@"CustomIconSizeEnabled" domain:SB_DOMAIN value:@(on)];
        [self dcWriteKey:@"ForceCustomCornerRadius" domain:SB_DOMAIN value:@(on)];
    }

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.spark.snowboardprefs/reload"), NULL, NULL, YES);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.king.desktopcustom/settings.changed"), NULL, NULL, YES);
}

// 首次进入：确保引擎开关打开、我方默认值写入、双通知刷新
- (void)dcEnsureEnabled {
    [self dcWriteKey:@"CustomCornerRadiusEnabled" domain:SB_DOMAIN value:@YES];
    [self dcWriteKey:@"CustomIconSizeEnabled"     domain:SB_DOMAIN value:@YES];
    [self dcWriteKey:@"ForceCustomCornerRadius"   domain:SB_DOMAIN value:@YES];
    if ([self dcReadKey:@"Enabled" domain:DC_DOMAIN def:nil] == nil)
        [self dcWriteKey:@"Enabled" domain:DC_DOMAIN value:@YES];
    if ([self dcReadKey:@"FolderFollow" domain:DC_DOMAIN def:nil] == nil)
        [self dcWriteKey:@"FolderFollow" domain:DC_DOMAIN value:@YES];
    id sbR = [self dcReadKey:@"CustomCornerRadius" domain:SB_DOMAIN def:@13.0];
    if ([self dcReadKey:@"CornerRadius" domain:DC_DOMAIN def:nil] == nil)
        [self dcWriteKey:@"CornerRadius" domain:DC_DOMAIN value:sbR];

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.spark.snowboardprefs/reload"), NULL, NULL, YES);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("com.king.desktopcustom/settings.changed"), NULL, NULL, YES);
}

@end
