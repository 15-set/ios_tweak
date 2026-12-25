#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <math.h>

static NSString *const kKYADomain = @"com.king.killyourapps";
static NSString *const kKYAPlist  = @"/var/mobile/Library/Preferences/com.king.killyourapps.plist";

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (NSArray *)allInstalledApplications;
@end

@interface LSApplicationProxy : NSObject
@property(readonly) NSString *bundleIdentifier;
@property(readonly) NSString *localizedName;
@property(readonly) NSString *applicationType;
@end

#pragma mark - shared helpers

// 递归找到 cell 里的 UITextField（PSEditTextCell 内部是 UITextField）
static UITextField *KYAFindTextField(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) return (UITextField *)view;
    for (UIView *sub in view.subviews) {
        UITextField *tf = KYAFindTextField(sub);
        if (tf) return tf;
    }
    return nil;
}

// 把可编辑的数值显示成蓝色，提示用户可以点按修改
static void KYAStyleEditableCell(UITableViewCell *cell) {
    UITextField *tf = KYAFindTextField(cell);
    if (!tf) return;
    tf.textColor = [UIColor systemBlueColor];
    tf.tintColor = [UIColor systemBlueColor];
}

static NSDictionary *KYAReadPrefs(void) {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kKYAPlist];
    return [p isKindOfClass:NSDictionary.class] ? p : @{};
}

static BOOL KYAIsThirdPartyBundle(NSString *bid) {
    if (![bid isKindOfClass:NSString.class] || bid.length < 3) return NO;
    NSArray *blocked = @[@"com.apple.", @"com.saurik.", @"com.opa334.", @"com.roothide."];
    for (NSString *prefix in blocked) if ([bid hasPrefix:prefix]) return NO;
    return [bid containsString:@"."];
}

static BOOL KYAIsUsableName(NSString *name, NSString *bid) {
    if (![name isKindOfClass:NSString.class] || !name.length) return NO;
    if ([name isEqualToString:bid]) return NO;
    if ([name hasSuffix:@".app"]) return NO;
    return YES;
}

static void KYAAddApp(NSMutableDictionary *byId, NSString *bid, NSString *name) {
    if (!KYAIsThirdPartyBundle(bid)) return;
    if (![name isKindOfClass:NSString.class] || !name.length) name = bid;
    NSDictionary *old = byId[bid];
    NSString *oldName = [old isKindOfClass:NSDictionary.class] ? old[@"name"] : nil;
    // LS can expose the bundle identifier as localizedName. Let the filesystem
    // fallback replace that placeholder with CFBundleDisplayName/CFBundleName.
    if (!old || !KYAIsUsableName(oldName, bid)) {
        byId[bid] = @{ @"id": bid, @"name": name };
    }
}

// Enumerate installed user apps without relying solely on private LS APIs.
static NSArray *KYAInstalledApps(void) {
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];

    // 1) LSApplicationWorkspace (works inside Preferences on most jailbreaks)
    @try {
        id ws = [NSClassFromString(@"LSApplicationWorkspace") performSelector:@selector(defaultWorkspace)];
        if ([ws respondsToSelector:@selector(allInstalledApplications)]) {
            NSArray *apps = [ws allInstalledApplications];
            for (id app in apps) {
                NSString *type = [app respondsToSelector:@selector(applicationType)] ? [app applicationType] : nil;
                if (type.length && ![type isEqualToString:@"User"]) continue;
                NSString *bid  = [app respondsToSelector:@selector(bundleIdentifier)] ? [app bundleIdentifier] : nil;
                NSString *name = [app respondsToSelector:@selector(localizedName)] ? [app localizedName] : nil;
                KYAAddApp(byId, bid, name);
            }
        }
    } @catch (__unused NSException *e) {}

    // 2) Filesystem scan (fallback, and covers apps LS misses inside bundles)
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *roots = @[@"/var/containers/Bundle/Application"];

    for (NSString *root in roots) {
        NSArray *level1 = [fm contentsOfDirectoryAtPath:root error:NULL];
        for (NSString *d1 in level1) {
            NSString *p1 = [root stringByAppendingPathComponent:d1];
            NSArray *level2 = nil;
            // Layout A: root/<UUID>/<Name>.app
            if ([p1.pathExtension isEqualToString:@"app"]) {
                level2 = @[ p1 ];
            } else {
                level2 = [fm contentsOfDirectoryAtPath:p1 error:NULL];
            }
            for (NSString *d2 in level2) {
                NSString *appPath = [p1.pathExtension isEqualToString:@"app"] ? p1
                                                                             : [p1 stringByAppendingPathComponent:d2];
                if (![appPath.pathExtension isEqualToString:@"app"]) continue;
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                      [appPath stringByAppendingPathComponent:@"Info.plist"]];
                if (![info isKindOfClass:NSDictionary.class]) continue;
                NSString *bid = info[@"CFBundleIdentifier"];
                NSString *name = [info[@"CFBundleDisplayName"] isKindOfClass:NSString.class]
                    ? info[@"CFBundleDisplayName"] : nil;
                if (!name.length && [info[@"CFBundleName"] isKindOfClass:NSString.class]) {
                    name = info[@"CFBundleName"];
                }
                if (!name.length) name = [appPath.lastPathComponent stringByDeletingPathExtension];
                KYAAddApp(byId, bid, name);
            }
        }
    }

    NSArray *sorted = [byId.allValues sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [x[@"name"] localizedCaseInsensitiveCompare:y[@"name"]];
    }];
    return sorted;
}

#pragma mark - root list

@interface KYARootController : PSListController
@end

@implementation KYARootController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"KillYourApps";
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    // 注意：PSListController 的父类 PSViewController(UIViewController) 没有实现这个方法，
    // 不能调用 super，否则 unrecognized selector 闪退。
    KYAStyleEditableCell(cell);
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSMutableArray *a = [NSMutableArray array];

    PSSpecifier *(^sw)(NSString *, NSString *, id) = ^PSSpecifier *(NSString *name, NSString *key, id def) {
        PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                        target:self
                                                           set:@selector(setPreferenceValue:specifier:)
                                                           get:@selector(readPreferenceValue:)
                                                        detail:nil
                                                          cell:PSSwitchCell
                                                          edit:nil];
        [s setProperty:kKYADomain forKey:@"defaults"];
        [s setProperty:key forKey:@"key"];
        [s setProperty:def forKey:@"default"];
        [s setProperty:@"com.king.killyourapps/ReloadPrefs" forKey:@"PostNotification"];
        return s;
    };
    PSSpecifier *(^ed)(NSString *, NSString *, NSString *) = ^PSSpecifier *(NSString *name, NSString *key, NSString *def) {
        PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                        target:self
                                                           set:@selector(setPreferenceValue:specifier:)
                                                           get:@selector(readPreferenceValue:)
                                                        detail:nil
                                                          cell:PSEditTextCell
                                                          edit:nil];
        [s setProperty:kKYADomain forKey:@"defaults"];
        [s setProperty:key forKey:@"key"];
        [s setProperty:def forKey:@"default"];
        [s setProperty:def forKey:@"placeholder"];
        [s setProperty:@(UIKeyboardTypeNumberPad) forKey:@"keyboardType"];
        return s;
    };

    PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"自动清理"];
    [g1 setProperty:@"关闭后，所有后台计时与清理行为停止。" forKey:@"footerText"];
    [a addObject:g1];
    [a addObject:sw(@"总开关", @"Enabled", @YES)];

    PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"清理模式与应用规则"];
    [g2 setProperty:@"白名单（打开，默认）：只清理勾选的 App，未勾选的不清理；名单为空 = 什么都不清理。\n"
                    @"黑名单（关闭）：勾选 = 全局保护名单，任何模式都不会清理它；其余 App 到期后清理。\n"
                    @"每个 App 的后台超时默认 5 分钟，可自行设置 1～10080 分钟。" forKey:@"footerText"];
    [a addObject:g2];
    [a addObject:sw(@"白名单模式（关闭=黑名单）", @"WhitelistMode", @YES)];
    PSSpecifier *link = [PSSpecifier preferenceSpecifierNamed:@"应用规则（App 与超时）"
                                                       target:self
                                                          set:nil
                                                          get:nil
                                                       detail:NSClassFromString(@"KYAAppsController")
                                                         cell:PSLinkCell
                                                         edit:nil];
    [a addObject:link];

    PSSpecifier *g3 = [PSSpecifier groupSpecifierWithName:@"内存感知清理"];
    [g3 setProperty:@"App 到期后，只有空闲+可回收内存低于阈值或压力等级 ≥ urgent(2) 才清理。默认 250MB。\n"
                    @"关闭 = 到时间就清理。锁屏时降到每 60 秒检查；解锁后空闲每 30 秒、有压力每 5 秒。\n"
                    @"蓝色的数字都可以直接点按修改。" forKey:@"footerText"];
    [a addObject:g3];
    [a addObject:sw(@"仅在内存紧张时清理", @"MemoryGate", @YES)];
    [a addObject:ed(@"压力阈值（可用内存 MB）", @"MemoryGateMB", @"250")];
    [a addObject:ed(@"保留最近使用 App 数", @"KeepRecentCount", @"2")];
    [a addObject:sw(@"播放音频的 App 不清理", @"SkipNowPlaying", @YES)];
    PSSpecifier *protectedLink = [PSSpecifier preferenceSpecifierNamed:@"保后台豁免名单"
                                                                  target:self
                                                                     set:nil
                                                                     get:nil
                                                                  detail:NSClassFromString(@"KYAProtectedAppsController")
                                                                    cell:PSLinkCell
                                                                    edit:nil];
    [a addObject:protectedLink];

    PSSpecifier *g4 = [PSSpecifier groupSpecifierWithName:@"极端压力紧急清理"];
    [g4 setProperty:@"压力等级 ≥ 设定值，或空闲+可回收内存 ≤ 设定 MB 时，不等超时，清理后台最久且未被保护的 App。默认等级 ≥ 2 或可用 ≤ 150MB。\n"
                    @"紧急时忽略白名单（默认开）：内存真告急时清理所有未保护的后台 App（保后台名单、黑名单、最近使用、播放中仍豁免）；关闭则严格按名单，白名单为空时什么都不清理。" forKey:@"footerText"];
    [a addObject:g4];
    [a addObject:sw(@"启用紧急清理", @"EmergencyClean", @YES)];
    [a addObject:ed(@"触发：压力等级 ≥", @"EmergencyVmLevel", @"2")];
    [a addObject:ed(@"触发：可用内存 ≤ MB", @"EmergencyMB", @"150")];
    [a addObject:sw(@"紧急时忽略白名单", @"EmergencyAllApps", @YES)];

    PSSpecifier *gNight = [PSSpecifier groupSpecifierWithName:@"夜间充电保护"];
    [gNight setProperty:@"开启后，在时间窗口内且正在充电时：不看内存阈值，所有可清理的后台 App 按“夜间超时”强制清理（黑名单 / 保后台名单 / 最近使用 / 播放中仍豁免）。\n"
                    @"用于防止夜间充电时系统频繁唤醒 App 造成内存堆积、重启。默认 23:00–07:00、超时 1 分钟。\n"
                    @"默认不清理“保后台豁免名单”；打开“夜间也清理保后台豁免 App”后，夜间保护名单也会参与夜间清理。\n"
                    @"时间/超时等蓝色数字可直接点按修改。" forKey:@"footerText"];
    [a addObject:gNight];
    [a addObject:sw(@"启用夜间充电保护", @"NightChargeGuard", @NO)];
    [a addObject:sw(@"夜间也清理保后台豁免 App", @"NightCleanProtected", @NO)];
    [a addObject:ed(@"开始时间（0–23 点）", @"NightStartHour", @"23")];
    [a addObject:ed(@"结束时间（0–23 点）", @"NightEndHour", @"7")];
    [a addObject:ed(@"夜间后台超时（分钟）", @"NightTimeoutMin", @"1")];

    PSSpecifier *g5 = [PSSpecifier groupSpecifierWithName:@"使用说明"];
    [g5 setProperty:@"1. 打开总开关，按需选择白名单或黑名单。\n"
                    @"2. 进「应用规则」勾选 App；每个 App 下方可改后台超时（分钟，最小 1，默认 5）。\n"
                    @"3. 切到后台开始计时；到期后内存宽裕则延后，有压力才清理。\n"
                    @"4. 白名单为空时不做定期清理；但“紧急时忽略白名单”默认开，内存告急时仍会清理未保护的 App（黑名单/保后台名单里的不动）。\n"
                    @"5. 最近使用、播放音频、黑名单与“保后台名单”（MemKeeper 里勾选的 App）会豁免；系统关键进程不会被清理。\n"
                    @"6. 默认是白名单模式：不勾任何 App 就不会清理定时后台；紧急兜底也遵守名单（“紧急时忽略白名单”默认关）。" forKey:@"footerText"];
    [a addObject:g5];

    _specifiers = [a copy];
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)s {
    NSDictionary *p = KYAReadPrefs();
    NSString *key = [s propertyForKey:@"key"];
    if ([key isEqualToString:@"Enabled"]) {
        return p[@"Enabled"] ? @([p[@"Enabled"] boolValue]) : @YES;
    }
    if ([key isEqualToString:@"WhitelistMode"]) {
        return p[@"WhitelistMode"] ? @([p[@"WhitelistMode"] boolValue]) : @YES;
    }
    return p[key] ?: [s propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p = [KYAReadPrefs() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [s propertyForKey:@"key"];
    p[key] = value ?: [s propertyForKey:@"default"];
    [p writeToFile:kKYAPlist atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.king.killyourapps/ReloadPrefs"), NULL, NULL, YES);
    if ([key isEqualToString:@"WhitelistMode"]) [self reloadSpecifiers];
}

@end
#pragma mark - app list (second level)

@interface KYAAppsController : PSListController <UISearchBarDelegate>
@property (nonatomic, strong) UISearchBar *kyaSearchBar;
@property (nonatomic, copy) NSArray *kyaApps;
@property (nonatomic, copy) NSString *kyaQuery;
@end

@implementation KYAAppsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"应用规则";

    CGFloat w = self.view.bounds.size.width;
    self.kyaSearchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, w, 44)];
    self.kyaSearchBar.delegate = self;
    self.kyaSearchBar.placeholder = @"搜索应用名称或标识符";
    self.kyaSearchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.kyaSearchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.kyaSearchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.kyaSearchBar.showsCancelButton = NO;
    [self.table setTableHeaderView:self.kyaSearchBar];

    self.kyaApps = KYAInstalledApps();
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    // 注意：PSListController 的父类 PSViewController(UIViewController) 没有实现这个方法，
    // 不能调用 super，否则 unrecognized selector 闪退。
    KYAStyleEditableCell(cell);
}

- (NSArray *)kyaFilteredApps {
    NSString *q = [self.kyaQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!q.length) return self.kyaApps;
    NSPredicate *pred = [NSPredicate predicateWithBlock:^BOOL(NSDictionary *app, NSDictionary *bindings) {
        return [app[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound ||
               [app[@"id"]   rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound;
    }];
    return [self.kyaApps filteredArrayUsingPredicate:pred];
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;

    if (!self.kyaApps) self.kyaApps = KYAInstalledApps();

    NSDictionary *prefs = KYAReadPrefs();
    BOOL whiteMode = prefs[@"WhitelistMode"] ? [prefs[@"WhitelistMode"] boolValue] : YES;
    NSArray *list = [self kyaFilteredApps];

    NSMutableArray *a = [NSMutableArray array];

    PSSpecifier *head = [PSSpecifier groupSpecifierWithName:(whiteMode
                                                             ? [NSString stringWithFormat:@"白名单模式 · 共 %lu 个应用", (unsigned long)self.kyaApps.count]
                                                             : [NSString stringWithFormat:@"黑名单模式 · 共 %lu 个应用", (unsigned long)self.kyaApps.count])];
    [head setProperty:(whiteMode
                        ? @"勾选的应用切到后台达到设定时间会被清理；未勾选的应用不受影响。"
                        : @"勾选的应用不会被自动清理；未勾选的应用达到设定时间会被清理。")
              forKey:@"footerText"];
    [a addObject:head];

    if (!list.count) {
        PSSpecifier *empty = [PSSpecifier groupSpecifierWithName:(self.kyaApps.count ? @"没有匹配的应用" : @"未能读取已安装应用列表")];
        if (!self.kyaApps.count) {
            [empty setProperty:@"若列表为空，请尝试重启设置或注销后重试。" forKey:@"footerText"];
        }
        [a addObject:empty];
        _specifiers = [a copy];
        return _specifiers;
    }

    for (NSDictionary *app in list) {
        NSString *bid = app[@"id"], *name = app[@"name"];

        PSSpecifier *sel = [PSSpecifier preferenceSpecifierNamed:name
                                                          target:self
                                                             set:@selector(setPreferenceValue:specifier:)
                                                             get:@selector(readPreferenceValue:)
                                                          detail:nil
                                                            cell:PSSwitchCell
                                                            edit:nil];
        [sel setProperty:kKYADomain forKey:@"defaults"];
        [sel setProperty:[@"selected." stringByAppendingString:bid] forKey:@"key"];
        [sel setProperty:@NO forKey:@"default"];
        [sel setProperty:bid forKey:@"KYAAppID"];
        [a addObject:sel];

        PSSpecifier *time = [PSSpecifier preferenceSpecifierNamed:@"  └ 后台超时（分钟）"
                                                           target:self
                                                              set:@selector(setPreferenceValue:specifier:)
                                                              get:@selector(readPreferenceValue:)
                                                           detail:nil
                                                             cell:PSEditTextCell
                                                             edit:nil];
        [time setProperty:kKYADomain forKey:@"defaults"];
        [time setProperty:[@"timeout." stringByAppendingString:bid] forKey:@"key"];
        [time setProperty:@"5" forKey:@"default"];
        [time setProperty:@(UIKeyboardTypeNumberPad) forKey:@"keyboardType"];
        [time setProperty:@"5" forKey:@"placeholder"];
        [time setProperty:bid forKey:@"KYAAppID"];
        [a addObject:time];
    }

    _specifiers = [a copy];
    return _specifiers;
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.kyaQuery = searchText ?: @"";
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.kyaQuery = @"";
    _specifiers = nil;
    [self reloadSpecifiers];
    [searchBar resignFirstResponder];
}

- (id)readPreferenceValue:(PSSpecifier *)s {
    NSDictionary *p = KYAReadPrefs();
    NSString *key = [s propertyForKey:@"key"];
    if ([key hasPrefix:@"selected."]) {
        NSString *listKey = (p[@"WhitelistMode"] ? [p[@"WhitelistMode"] boolValue] : YES) ? @"WhitelistApps" : @"BlacklistApps";
        NSArray *arr = [p[listKey] isKindOfClass:NSArray.class] ? p[listKey] : @[];
        return @([arr containsObject:[key substringFromIndex:9]]);
    }
    if ([key hasPrefix:@"timeout."]) {
        id v = [p[@"Timeouts"] isKindOfClass:NSDictionary.class] ? p[@"Timeouts"][[key substringFromIndex:8]] : nil;
        return v ?: @"5";
    }
    return p[key] ?: [s propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p = [KYAReadPrefs() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [s propertyForKey:@"key"];

    if ([key hasPrefix:@"selected."]) {
        NSString *listKey = (p[@"WhitelistMode"] ? [p[@"WhitelistMode"] boolValue] : YES) ? @"WhitelistApps" : @"BlacklistApps";
        NSMutableSet *set = [NSMutableSet setWithArray:([p[listKey] isKindOfClass:NSArray.class] ? p[listKey] : @[])];
        NSString *bid = [key substringFromIndex:9];
        if ([value boolValue]) [set addObject:bid]; else [set removeObject:bid];
        p[listKey] = set.allObjects;
    } else if ([key hasPrefix:@"timeout."]) {
        NSMutableDictionary *d = [p[@"Timeouts"] isKindOfClass:NSDictionary.class] ? [p[@"Timeouts"] mutableCopy] : [NSMutableDictionary dictionary];
        double n = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 5;
        if (!isfinite(n) || n < 1) n = 1;
        if (n > 10080) n = 10080;
        d[[key substringFromIndex:8]] = @((NSInteger)n);
        p[@"Timeouts"] = d;
    } else {
        p[key] = value ?: [s propertyForKey:@"default"];
    }

    [p writeToFile:kKYAPlist atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.king.killyourapps/ReloadPrefs"), NULL, NULL, YES);
}

@end





#pragma mark - standalone protected-app list

@interface KYAProtectedAppsController : PSListController <UISearchBarDelegate>
@property(nonatomic,strong) UISearchBar *protectedSearchBar;
@property(nonatomic,copy) NSArray *protectedApps;
@property(nonatomic,copy) NSString *protectedQuery;
@end

@implementation KYAProtectedAppsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"保后台豁免名单";
    self.protectedSearchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 44)];
    self.protectedSearchBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.protectedSearchBar.placeholder = @"搜索要保后台的 App";
    self.protectedSearchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.protectedSearchBar.delegate = self;
    [self.table setTableHeaderView:self.protectedSearchBar];
    self.protectedApps = KYAInstalledApps();
}

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView; (void)indexPath;
    KYAStyleEditableCell(cell);
}

- (NSArray *)filteredProtectedApps {
    NSString *q=[self.protectedQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return self.protectedApps;
    NSPredicate *pred=[NSPredicate predicateWithBlock:^BOOL(NSDictionary *app, NSDictionary *bindings) {
        return [app[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch].location!=NSNotFound ||
               [app[@"id"] rangeOfString:q options:NSCaseInsensitiveSearch].location!=NSNotFound;
    }];
    return [self.protectedApps filteredArrayUsingPredicate:pred];
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    if (!self.protectedApps) self.protectedApps=KYAInstalledApps();
    NSArray *list=[self filteredProtectedApps];
    NSMutableArray *a=[NSMutableArray array];
    PSSpecifier *head=[PSSpecifier groupSpecifierWithName:[NSString stringWithFormat:@"保后台豁免（已选 %@ 个）", @([self selectedProtectedApps].count)]];
    [head setProperty:@"勾选的 App 在定期清理、内存压力清理、极端紧急清理、夜间充电保护中全部豁免。蓝色数字是可编辑项。" forKey:@"footerText"];
    [a addObject:head];
    for (NSDictionary *app in list) {
        NSString *bid=app[@"id"], *name=app[@"name"];
        if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
        PSSpecifier *row=[PSSpecifier preferenceSpecifierNamed:name ?: bid target:self
                                                            set:@selector(setProtectedValue:specifier:)
                                                            get:@selector(readProtectedValue:)
                                                         detail:nil cell:PSSwitchCell edit:nil];
        [row setProperty:bid forKey:@"protectedBundleID"];
        [a addObject:row];
    }
    _specifiers=[a copy];
    return _specifiers;
}

- (NSArray *)selectedProtectedApps {
    NSDictionary *p=KYAReadPrefs();
    return [p[@"ProtectedApps"] isKindOfClass:NSArray.class] ? p[@"ProtectedApps"] : @[];
}

- (id)readProtectedValue:(PSSpecifier *)s {
    return @([[self selectedProtectedApps] containsObject:[s propertyForKey:@"protectedBundleID"]]);
}

- (void)setProtectedValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p=[KYAReadPrefs() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableSet *set=[NSMutableSet setWithArray:[p[@"ProtectedApps"] isKindOfClass:NSArray.class] ? p[@"ProtectedApps"] : @[]];
    NSString *bid=[s propertyForKey:@"protectedBundleID"];
    if ([value boolValue]) [set addObject:bid]; else [set removeObject:bid];
    p[@"ProtectedApps"]=set.allObjects;
    [p writeToFile:kKYAPlist atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.king.killyourapps/ReloadPrefs"), NULL, NULL, YES);
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)text {
    (void)searchBar;
    self.protectedQuery=text ?: @"";
    _specifiers=nil;
    [self reloadSpecifiers];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar { [searchBar resignFirstResponder]; }

@end
