// DesktopCustomPrefs 5.0.0 —— SnowBoard 设置面板（三合一基础版 · 完全自包含 bundle）
//
// 【5.0.0 架构重写】本设置面板是 SnowBoard 全部设置项的统一入口：
//   · 直接读写 SnowBoard 自己的偏好域 com.spark.snowboardprefs（用户 2026-12-18 明确要求
//     "用 SnowBoard 的圆角和大小缩放设置"）—— SnowBoard 本体负责执行圆角/大小/主题/图标选项。
//   · 改值即写真相源 + mirror plist + post com.spark.snowboard.refresh，SnowBoard 收到立即重绘。
//   · 本 bundle 不 hook 任何类、不改任何系统行为，只是一个 PreferenceLoader 设置页。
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

// 真相源 = SnowBoard 自己的域
#define SB_DOMAIN   @"com.spark.snowboardprefs"
#define SB_REFRESH  @"com.spark.snowboard.refresh"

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
    [self sbEnsureDefaults];
}

// ---- 真相源读写（文件优先 + CFPreferences 回退，清缓存后仍可用）----
- (id)sbReadKey:(NSString *)key def:(id)def {
    NSString *rel = [SB_DOMAIN stringByAppendingString:@".plist"];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           [base stringByAppendingPathComponent:rel]];
        id v = [d objectForKey:key];
        if (v) return v;
    }
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)SB_DOMAIN));
    return (v != nil) ? v : def;
}

- (void)sbWriteKey:(NSString *)key value:(id)value {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             (__bridge CFStringRef)SB_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)SB_DOMAIN);
    [self sbMirrorPlist];
}

- (void)sbMirrorPlist {
    NSString *rel = [SB_DOMAIN stringByAppendingString:@".plist"];
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
                           [base stringByAppendingPathComponent:rel]];
        if (d) [merged addEntriesFromDictionary:d];
    }
    NSArray *keys = CFBridgingRelease(CFPreferencesCopyKeyList((__bridge CFStringRef)SB_DOMAIN,
                                        kCFPreferencesAnyUser, kCFPreferencesAnyHost));
    for (NSString *k in keys ?: @[]) {
        id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)k,
                                    (__bridge CFStringRef)SB_DOMAIN));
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

- (void)sbPostRefresh {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (CFStringRef)SB_REFRESH, NULL, NULL, YES);
}

// ---- PreferenceLoader 自定义读写：每个控件改值立即写 SnowBoard 真相源 + 通知 SnowBoard 重绘 ----
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    id def = [specifier propertyForKey:@"default"];
    if (key == nil) return def;
    return [self sbReadKey:key def:def];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key == nil) return;
    [self sbWriteKey:key value:value];
    [self sbPostRefresh];  // SnowBoard 收到后立即重绘图标/圆角/文件夹
    [self performSelector:@selector(reload) withObject:nil afterDelay:0.1];
}

// SnowBoard 面板按钮动作：强制刷新（对齐 SnowBoard 的 FORCE_REFRESH）
- (void)applyChanges {
    [self sbPostRefresh];
}

// 首次进入写 SnowBoard 默认值（只补缺失键，绝不覆盖 SnowBoard 已有设置）
- (void)sbEnsureDefaults {
    NSDictionary *defaults = @{
        @"Enabled":                        @YES,
        @"CustomCornerRadiusEnabled":      @YES,
        @"CustomCornerRadius":             @13.0,
        @"CustomIconSizeEnabled":          @NO,
        @"CustomIconSize":                 @1.0,
        @"CustomIconSizeBadgesEnabled":    @YES,
        @"HideLabels":                     @NO,
        @"HideLabelDots":                  @NO,
        @"HideIconOverlays":               @NO,
        @"ForceLegacyThemes":              @NO,
        @"Force3Icons":                    @NO,
        @"HidePopUp":                      @NO,
        @"LoadInCarPlay":                  @NO,
        @"BadgeTheming":                   @YES
    };
    BOOL wrote = NO;
    for (NSString *k in defaults) {
        if ([self sbReadKey:k def:nil] == nil) {
            [self sbWriteKey:k value:[defaults objectForKey:k]];
            wrote = YES;
        }
    }
    if (wrote) [self sbPostRefresh];
}

@end
