// Keyboardhook 合并版设置面板控制器
// 保留原偏好域 com.baiy.keyboardhook 与 ReloadPrefs 通知；
// enableGlassBoard 开关额外写/删标记文件，供 kbrc.dylib 实时判断启用状态。
#import <Foundation/Foundation.h>
#import <Preferences/Preferences.h>
#import <CoreFoundation/CoreFoundation.h>

@interface PSSpecifier (KHMerge)
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController (KHMerge)
- (id)readPreferenceValue:(PSSpecifier *)specifier;
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier;
@end

@interface KeyboardHookRootListController : PSListController
@end

static NSString *const kGlassOffMarker = @"/var/mobile/Library/Preferences/com.baiy.keyboardhook.glass_off";

@implementation KeyboardHookRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSString *defaults = [specifier propertyForKey:@"defaults"];
    if ([key isEqualToString:@"enableGlassBoard"]) {
        BOOL markerExists = [[NSFileManager defaultManager] fileExistsAtPath:kGlassOffMarker];
        return @(markerExists ? NO : YES);
    }
    id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)defaults));
    if (value == nil) value = [specifier propertyForKey:@"default"];
    return value ?: @NO;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    NSString *defaults = [specifier propertyForKey:@"defaults"];
    if (key != nil && defaults != nil && value != nil) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)defaults);
        CFPreferencesAppSynchronize((__bridge CFStringRef)defaults);
    }
    if ([key isEqualToString:@"enableGlassBoard"]) {
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([value boolValue]) {
            if ([fm fileExistsAtPath:kGlassOffMarker]) [fm removeItemAtPath:kGlassOffMarker error:nil];
        } else if (![fm fileExistsAtPath:kGlassOffMarker]) {
            [fm createFileAtPath:kGlassOffMarker contents:[NSData data] attributes:nil];
        }
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.baiy.keyboardhook/ReloadPrefs"), NULL, NULL, YES);
}

@end
