// DesktopCustomPrefs 2.0 —— 完全自包含设置面板（零外部依赖）
//
// 所有控件读写本插件自己的偏好域 com.king.desktopcustom，不碰任何第三方插件的 plist / 通知。
// 改值即写真相源 + post com.king.desktopcustom/settings.changed，注入的 dylib 收到后立即重绘。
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

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"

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
    [self dcEnsureDefaults];
}

// ---- 真相源读写（CFPreferences + 真实 plist 回退）----
- (id)dcReadKey:(NSString *)key def:(id)def {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)DC_DOMAIN));
    if (v == nil) {
        NSString *rel = [DC_DOMAIN stringByAppendingString:@".plist"];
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

- (void)dcWriteKey:(NSString *)key value:(id)value {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)DC_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)DC_DOMAIN);
    [self dcMirrorPlist];
}

- (void)dcMirrorPlist {
    NSString *rel = [DC_DOMAIN stringByAppendingString:@".plist"];
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           [base stringByAppendingPathComponent:rel]];
        if (d) [merged addEntriesFromDictionary:d];
    }
    NSArray *keys = CFBridgingRelease(CFPreferencesCopyKeyList((__bridge CFStringRef)DC_DOMAIN,
                                        kCFPreferencesAnyUser, kCFPreferencesAnyHost));
    for (NSString *k in keys ?: @[]) {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)k,
                                    (__bridge CFStringRef)DC_DOMAIN));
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

- (void)dcPostChanged {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (CFStringRef)DC_NOTIFY, NULL, NULL, YES);
}

// ---- PreferenceLoader 自定义读写：每个控件改值立即写真相源 + 通知立即生效 ----
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    id def = [specifier propertyForKey:@"default"];
    if (key == nil) return def;
    return [self dcReadKey:key def:def];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key == nil) return;
    [self dcWriteKey:key value:value];
    [self dcPostChanged];  // dylib 收到后重绘图标 / 更新文件夹圆角，无需注销
}

// 首次进入写入默认值（只在缺失时写，不覆盖用户已设的值）
- (void)dcEnsureDefaults {
    NSDictionary *defaults = @{
        @"Enabled":         @YES,
        @"IconSizeEnabled": @NO,
        @"IconSize":        @1.0,
        @"CornerEnabled":   @NO,
        @"CornerRadius":    @13.0,
        @"FolderFollow":    @YES
    };
    BOOL wrote = NO;
    for (NSString *k in defaults) {
        if ([self dcReadKey:k def:nil] == nil) {
            [self dcWriteKey:k value:[defaults objectForKey:k]];
            wrote = YES;
        }
    }
    if (wrote) [self dcPostChanged];
}

@end
