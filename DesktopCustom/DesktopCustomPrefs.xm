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
    // 拖滑块即自动打开对应子开关，避免“滑块动了但没效果”的坑
    if ([key isEqualToString:@"IconSize"]) {
        [self dcWriteKey:@"IconSizeEnabled" value:@YES];
    } else if ([key isEqualToString:@"CornerRadius"]) {
        [self dcWriteKey:@"CornerEnabled" value:@YES];
    }
    [self dcPostChanged];  // dylib 收到后清缓存重绘图标 / 更新文件夹圆角
    [self performSelector:@selector(reload) withObject:nil afterDelay:0.1];
}

// 立即应用按钮：强制发一次变更通知，让 dylib 重新读偏好并清缓存重绘
- (void)dcApplyNow {
    [self dcPostChanged];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已应用"
        message:@"返回桌面查看效果；若桌面仍在后台，请切换一次页面。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 首次进入写默认值；2.2.0 一次性迁移把两个子开关打开（滑块直接可用）
- (void)dcEnsureDefaults {
    NSDictionary *defaults = @{
        @"Enabled":         @YES,
        @"IconSizeEnabled": @YES,
        @"IconSize":        @1.0,
        @"CornerEnabled":   @YES,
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
    if (![[self dcReadKey:@"AppliedVersion" def:nil] isEqualToString:@"2.2.0"]) {
        [self dcWriteKey:@"IconSizeEnabled" value:@YES];
        [self dcWriteKey:@"CornerEnabled" value:@YES];
        [self dcWriteKey:@"FolderFollow" value:@YES];
        [self dcWriteKey:@"AppliedVersion" value:@"2.2.0"];
        wrote = YES;
    }
    if (wrote) [self dcPostChanged];
}

@end
