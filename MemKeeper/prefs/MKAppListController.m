#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kMKDomain = @"com.15set.memkeeper";

static id MKReadPrefObject(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kMKDomain);
    if (!value) return nil;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result;
}

static void MKWritePrefObject(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kMKDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMKDomain);
}

@interface MKAppListController : PSListController <UISearchBarDelegate>
@property (nonatomic, strong) NSArray *allApps;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, copy) NSString *query;
- (id)readAppValue:(PSSpecifier *)specifier;
- (void)writeAppValue:(id)value specifier:(PSSpecifier *)specifier;
@end

@implementation MKAppListController

- (void)loadApps {
    id stored = MKReadPrefObject(@"installedApps");
    self.allApps = [stored isKindOfClass:[NSArray class]] ? stored : @[];
}

- (void)viewDidLoad {
    [self loadApps];
    [super viewDidLoad];
    self.title = @"选择要保护的 App";

    UITableView *table = self.table;
    UISearchBar *bar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, table.bounds.size.width, 44)];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    bar.placeholder = @"搜索 App 名称或 Bundle ID";
    bar.searchBarStyle = UISearchBarStyleMinimal;
    bar.delegate = self;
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

- (NSString *)storedCSV {
    id value = MKReadPrefObject(@"protectApps");
    if ([value isKindOfClass:[NSArray class]]) return [(NSArray *)value componentsJoinedByString:@","];
    if ([value isKindOfClass:[NSString class]]) return value;
    return @"";
}

- (NSArray *)storedApps {
    NSString *csv = [self storedCSV];
    if (!csv.length) return @[];
    return [csv componentsSeparatedByString:@","];
}

- (void)saveStoredApps:(NSArray *)apps {
    MKWritePrefObject(@"protectApps", apps ?: @[]);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.changed"), NULL, NULL, true);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.refreshapps"), NULL, NULL, true);
}

- (NSArray *)filteredApps {
    NSString *query = [self.query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!query.length) return self.allApps;
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *app in self.allApps) {
        if (![app isKindOfClass:[NSDictionary class]]) continue;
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
                                    : @"被勾选的 App 在后台时，守护进程会把它的 jetsam 优先级从 3 提到 8/9。"
              forKey:@"footerText"];
    [result addObject:group];

    if (!apps.count) {
        PSSpecifier *empty = [PSSpecifier groupSpecifierWithName:
            query.length ? @"没有匹配的 App" : @"暂无 App 列表"];
        [empty setProperty:query.length ? @"换个关键词试试，或清空搜索框。"
                                        : @"请先返回桌面，等待几秒后重新进入设置。"
                  forKey:@"footerText"];
        [result addObject:empty];
    }
    for (NSDictionary *app in apps) {
        if (![app isKindOfClass:[NSDictionary class]]) continue;
        NSString *bundle = app[@"id"];
        NSString *name = app[@"name"];
        if (![bundle isKindOfClass:[NSString class]] || !bundle.length) continue;
        if (![name isKindOfClass:[NSString class]] || !name.length) name = bundle;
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
    (void)searchBar;
    self.query = searchText ?: @"";
    [self rebuildSpecifiers];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.query = @"";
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
