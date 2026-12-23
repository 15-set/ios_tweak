#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <math.h>

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (NSArray *)allInstalledApplications;
@end
@interface LSApplicationProxy : NSObject
@property(readonly) NSString *bundleIdentifier;
@property(readonly) NSString *localizedName;
@end

@interface KYAListController : PSListController
@end

@implementation KYAListController
- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSMutableArray *a = [NSMutableArray array];
    [a addObject:[PSSpecifier groupSpecifierWithName:@"自动清理"]];
    PSSpecifier *(^sw)(NSString *, NSString *, id) = ^PSSpecifier *(NSString *name, NSString *key, id def) {
        PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSSwitchCell edit:nil];
        [s setProperty:@"com.snail.killyourapps" forKey:@"defaults"];
        [s setProperty:key forKey:@"key"];
        [s setProperty:def forKey:@"default"];
        [s setProperty:@"com.snail.killyourapps/ReloadPrefs" forKey:@"PostNotification"];
        return s;
    };
    [a addObject:sw(@"总开关", @"Enabled", @YES)];
    [a addObject:sw(@"白名单模式（关闭则为黑名单模式）", @"WhitelistMode", @NO)];
    PSSpecifier *ruleGroup = [PSSpecifier groupSpecifierWithName:@"应用规则"];
    [ruleGroup setProperty:@"每个应用显示选择开关与超时分钟数；最低 1 分钟。默认超时 1 分钟。" forKey:@"footerText"];
    [a addObject:ruleGroup];
    NSArray *apps = @[];
    @try { apps = [[LSApplicationWorkspace defaultWorkspace] allInstalledApplications] ?: @[]; } @catch (__unused NSException *e) {}
    NSMutableArray *sorted = [NSMutableArray array];
    for (id app in apps) {
        NSString *bid = [app respondsToSelector:@selector(bundleIdentifier)] ? [app bundleIdentifier] : nil;
        NSString *name = [app respondsToSelector:@selector(localizedName)] ? [app localizedName] : nil;
        if (bid.length && name.length) [sorted addObject:@{ @"id":bid, @"name":name }];
    }
    [sorted sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) { return [x[@"name"] localizedCaseInsensitiveCompare:y[@"name"]]; }];
    for (NSDictionary *app in sorted) {
        NSString *bid = app[@"id"], *name = app[@"name"];
        NSString *selectedKey = [@"selected." stringByAppendingString:bid];
        NSString *timeoutKey = [@"timeout." stringByAppendingString:bid];
        PSSpecifier *select = sw(name, selectedKey, @NO);
        [select setProperty:bid forKey:@"KYAAppID"];
        [a addObject:select];
        PSSpecifier *time = [PSSpecifier preferenceSpecifierNamed:[NSString stringWithFormat:@"%@ 超时（分钟）", name] target:self set:@selector(setPreferenceValue:specifier:) get:@selector(readPreferenceValue:) detail:nil cell:PSEditTextCell edit:nil];
        [time setProperty:@"com.snail.killyourapps" forKey:@"defaults"];
        [time setProperty:timeoutKey forKey:@"key"];
        [time setProperty:@"1" forKey:@"default"];
        [time setProperty:@(UIKeyboardTypeNumberPad) forKey:@"keyboardType"];
        [time setProperty:@"1" forKey:@"placeholder"];
        [time setProperty:@"com.snail.killyourapps/ReloadPrefs" forKey:@"PostNotification"];
        [time setProperty:bid forKey:@"KYAAppID"];
        [a addObject:time];
    }
    _specifiers = [a copy];
    return _specifiers;
}
- (id)readPreferenceValue:(PSSpecifier *)s {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.snail.killyourapps.plist"] ?: @{};
    NSString *key = [s propertyForKey:@"key"];
    if ([key hasPrefix:@"selected."]) {
        NSString *listKey = [p[@"WhitelistMode"] boolValue] ? @"WhitelistApps" : @"BlacklistApps";
        return @([p[listKey] containsObject:[key substringFromIndex:9]]);
    }
    if ([key hasPrefix:@"timeout."]) return p[@"Timeouts"][[key substringFromIndex:8]] ?: @"1";
    return p[key] ?: [s propertyForKey:@"default"];
}
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)s {
    NSString *path = @"/var/mobile/Library/Preferences/com.snail.killyourapps.plist";
    NSMutableDictionary *p = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [s propertyForKey:@"key"];
    if ([key hasPrefix:@"selected."]) {
        NSString *listKey = [p[@"WhitelistMode"] boolValue] ? @"WhitelistApps" : @"BlacklistApps";
        NSMutableSet *set = [NSMutableSet setWithArray:p[listKey] ?: @[]];
        NSString *bid = [key substringFromIndex:9];
        [value boolValue] ? [set addObject:bid] : [set removeObject:bid];
        p[listKey] = set.allObjects;
    } else if ([key hasPrefix:@"timeout."]) {
        NSMutableDictionary *d = [p[@"Timeouts"] mutableCopy] ?: [NSMutableDictionary dictionary];
        double n = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 1;
        if (!isfinite(n) || n < 1) n = 1;
        if (n > 10080) n = 10080;
        d[[key substringFromIndex:8]] = @((NSInteger)n);
        p[@"Timeouts"] = d;
    } else p[key] = value ?: [s propertyForKey:@"default"];
    [p writeToFile:path atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.snail.killyourapps/ReloadPrefs"), NULL, NULL, YES);
    if ([key isEqualToString:@"WhitelistMode"]) [self reloadSpecifiers];
}
@end
