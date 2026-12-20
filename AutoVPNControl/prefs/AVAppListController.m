#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kAVSelDomain = @"com.15set.autovpncontrol";

@interface AVAppListController : PSListController
@property (nonatomic, copy) NSString *prefKey;
- (id)readAppValue:(PSSpecifier *)specifier;
- (void)writeAppValue:(id)value specifier:(PSSpecifier *)specifier;
@end

@implementation AVAppListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self.prefKey isEqualToString:@"needVPNApps"] ? @"需要 VPN 的 App" : @"不需要 VPN 的 App";
}

- (NSString *)storedCSV {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)self.prefKey, (__bridge CFStringRef)kAVSelDomain);
    NSString *csv = value ? [(__bridge id)value copy] : @"";
    if (value) CFRelease(value);
    return [csv isKindOfClass:[NSString class]] ? csv : @"";
}

- (NSArray *)storedApps {
    NSString *csv = [self storedCSV];
    if (!csv.length) return @[];
    return [csv componentsSeparatedByString:@","];
}

- (void)saveStoredApps:(NSArray *)apps {
    NSString *csv = [apps componentsJoinedByString:@","];
    CFPreferencesSetAppValue((__bridge CFStringRef)self.prefKey, (__bridge CFStringRef)csv, (__bridge CFStringRef)kAVSelDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVSelDomain);
}

- (NSArray *)installedApps {
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("installedApps"), (__bridge CFStringRef)kAVSelDomain);
    NSArray *apps = value ? [(__bridge id)value copy] : @[];
    if (value) CFRelease(value);
    return [apps isKindOfClass:[NSArray class]] ? apps : @[];
}

- (NSArray *)specifiers {
    NSArray *cached = [self valueForKey:@"_specifiers"];
    if (cached) return cached;

    NSMutableArray *result = [NSMutableArray array];
    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:@"勾选后自动生效（可多选）"];
    [group setProperty:@"切换到该 App 时，插件按这张列表自动连接或断开当前选定的 VPN。" forKey:@"footerText"];
    [result addObject:group];

    NSArray *apps = [self installedApps];
    if (!apps.count) {
        PSSpecifier *empty = [PSSpecifier groupSpecifierWithName:@"暂无 App 列表"];
        [empty setProperty:@"请先回桌面，等待几秒后重新进入设置。" forKey:@"footerText"];
        [result addObject:empty];
    }
    for (NSDictionary *app in apps) {
        NSString *bundle = app[@"id"];
        NSString *name = app[@"name"];
        if (!bundle.length) continue;
        PSSpecifier *spec = [PSSpecifier preferenceSpecifierNamed:name
                                                          target:self
                                                             set:@selector(writeAppValue:specifier:)
                                                             get:@selector(readAppValue:)
                                                          detail:nil
                                                            cell:PSSwitchCell
                                                            edit:nil];
        [spec setProperty:bundle forKey:@"bundleID"];
        [result addObject:spec];
    }

    [self setValue:result forKey:@"_specifiers"];
    return result;
}

- (id)readAppValue:(PSSpecifier *)specifier {
    NSString *bundle = [specifier propertyForKey:@"bundleID"];
    return @([[self storedApps] containsObject:bundle]);
}

- (void)writeAppValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *bundle = [specifier propertyForKey:@"bundleID"];
    if (!bundle.length) return;
    NSMutableArray *apps = [[self storedApps] mutableCopy];
    BOOL on = [value boolValue];
    if (on && ![apps containsObject:bundle]) [apps addObject:bundle];
    if (!on) [apps removeObject:bundle];
    [self saveStoredApps:apps];
}

@end

@interface AVNeedListController : AVAppListController
@end

@interface AVNoNeedListController : AVAppListController
@end

@implementation AVNeedListController
- (NSString *)prefKey { return @"needVPNApps"; }
@end

@implementation AVNoNeedListController
- (NSString *)prefKey { return @"noNeedVPNApps"; }
@end
