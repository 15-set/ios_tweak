#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kAVSelDomain = @"com.15set.autovpncontrol";

@interface AVAppListController : PSListController <UISearchBarDelegate>
@property (nonatomic, copy) NSString *prefKey;
@property (nonatomic, strong) NSArray *allApps;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, copy) NSString *query;
- (id)readAppValue:(PSSpecifier *)specifier;
- (void)writeAppValue:(id)value specifier:(PSSpecifier *)specifier;
@end

@implementation AVAppListController

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"com.15set.autovpncontrol.ui.refresh" object:nil];
}

- (void)viewDidLoad {
    [self loadApps];
    [super viewDidLoad];
    self.title = [self.prefKey isEqualToString:@"needVPNApps"] ? @"需要 VPN 的 App" : @"不需要 VPN 的 App";

    NSString *savedQuery = [[NSUserDefaults standardUserDefaults] stringForKey:[@"AVSearch_" stringByAppendingString:self.prefKey ?: @""]];
    self.query = savedQuery ?: @"";

    UITableView *table = self.table;
    UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 44)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bar.placeholder = @"搜索 App 名称或 Bundle ID";
    bar.searchBarStyle = UISearchBarStyleMinimal;
    bar.delegate = self;
    bar.text = self.query;
    bar.showsCancelButton = YES;
    self.searchBar = bar;
    table.tableHeaderView = bar;

}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    NSUInteger before = self.allApps.count;
    [self loadApps];
    if (self.allApps.count != before) [self rebuildSpecifiers];
}

- (void)loadApps {
    self.allApps = [self installedApps] ?: @[];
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

- (NSArray *)filteredApps {
    NSString *query = [self.query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!query.length) return self.allApps;
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *app in self.allApps) {
        NSString *name = app[@"name"];
        NSString *bundle = app[@"id"];
        if (![name isKindOfClass:[NSString class]]) name = @"";
        if (![bundle isKindOfClass:[NSString class]]) bundle = @"";
        if ([name rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [bundle rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound) {
            [result addObject:app];
        }
    }
    return result;
}

- (NSArray *)buildSpecifiers {
    NSMutableArray *result = [NSMutableArray array];
    NSArray *apps = [self filteredApps];
    NSString *query = [self.query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    PSSpecifier *group = [PSSpecifier groupSpecifierWithName:
        query.length ? [NSString stringWithFormat:@"搜索结果（%lu 个）", (unsigned long)apps.count]
                     : @"勾选后自动生效（可多选）"];
    [group setProperty:query.length ? @"可在上方搜索框按 App 名称或 Bundle ID 过滤；清空搜索恢复完整列表。"
                                    : @"切换到该 App 时，插件按这张列表自动连接或断开当前选定的 VPN。"
              forKey:@"footerText"];
    [result addObject:group];

    if (!apps.count) {
        PSSpecifier *empty = [PSSpecifier groupSpecifierWithName:
            query.length ? @"没有匹配的 App" : @"暂无 App 列表"];
        [empty setProperty:query.length ? @"换个关键词试试，或清空搜索框。"
                                        : @"请先回桌面，等待几秒后重新进入设置。"
                  forKey:@"footerText"];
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
    return result;
}

- (NSArray *)specifiers {
    NSArray *cached = [self valueForKey:@"_specifiers"];
    if (cached) return cached;
    NSArray *built = [self buildSpecifiers];
    [self setValue:built forKey:@"_specifiers"];
    return built;
}

- (void)rebuildSpecifiers {
    NSArray *built = [self buildSpecifiers];
    NSArray *old = [[self valueForKey:@"_specifiers"] copy];
    if (old.count) {
        [self replaceContiguousSpecifiers:old withSpecifiers:built];
    } else {
        [self setValue:[built mutableCopy] forKey:@"_specifiers"];
    }
    [self.table reloadData];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.query = searchText ?: @"";
    [[NSUserDefaults standardUserDefaults] setObject:self.query forKey:[@"AVSearch_" stringByAppendingString:self.prefKey ?: @""]];
    [self rebuildSpecifiers];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.query = @"";
    [[NSUserDefaults standardUserDefaults] setObject:@"" forKey:[@"AVSearch_" stringByAppendingString:self.prefKey ?: @""]];
    [searchBar resignFirstResponder];
    [self rebuildSpecifiers];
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
