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

    PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"自动清理"];
    [g1 setProperty:@"关闭总开关后，所有后台计时与清理行为全部停止。" forKey:@"footerText"];
    [a addObject:g1];
    [a addObject:sw(@"总开关", @"Enabled", @YES)];

    PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"清理模式"];
    [g2 setProperty:@"白名单模式：只有勾选的应用会被清理。\n黑名单模式：勾选的应用不会被清理，其余应用都会在超时后被清理。" forKey:@"footerText"];
    [a addObject:g2];
    [a addObject:sw(@"白名单模式（关闭则为黑名单模式）", @"WhitelistMode", @NO)];

    PSSpecifier *gm = [PSSpecifier groupSpecifierWithName:@"内存感知清理（beta26 新增）"];
    [gm setProperty:@"开启后，App 超过后台超时时间也不会立刻被杀，只有系统内存有压力时才清理；内存宽裕时保留在后台。\n判定：kern.memorystatus_vm_pressure_level ≠ 0，或 kern.memorystatus_level（可用内存百分比）≤ 阈值。\n关闭“仅在内存紧张时清理”则恢复旧版：到时间就杀。" forKey:@"footerText"];
    [a addObject:gm];
    [a addObject:sw(@"仅在内存紧张时清理", @"MemoryGate", @YES)];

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
    [a addObject:ed(@"内存压力阈值（可用 %，默认 12）", @"MemoryGatePercent", @"12")];
    [a addObject:ed(@"保留最近使用 App 数（默认 2，0=关闭）", @"KeepRecentCount", @"2")];
    [a addObject:sw(@"正在播放音频的 App 不清理", @"SkipNowPlaying", @YES)];
    [a addObject:sw(@"尊重 MemKeeper 后台保活名单", @"RespectMemKeeper", @YES)];
    [a addObject:sw(@"极端内存压力时紧急清理最久未用 App", @"EmergencyClean", @YES)];
    [a addObject:ed(@"紧急阈值：vm pressure ≥（默认 2）", @"EmergencyVmLevel", @"2")];
    [a addObject:ed(@"紧急阈值：可用内存 ≤ %（默认 4）", @"EmergencyPercent", @"4")];

    PSSpecifier *g3 = [PSSpecifier groupSpecifierWithName:@"使用说明"];
    [g3 setProperty:@"1. 打开总开关，并按需选择白名单或黑名单模式。\n"
                    @"2. 进入下方「应用规则」，可搜索并勾选应用。\n"
                    @"3. 在每个应用下方填写后台超时时间，单位为分钟，最小 1 分钟，默认 1 分钟。\n"
                    @"4. 应用切到后台开始计时，达到设定时间后自动清理；切回前台会立即清零重新计时。\n"
                    @"5. 修改设置后无需重启，切换应用模式后请重新进入应用一次使其生效。\n"
                    @"6. 内存感知（beta26/27）：默认只在内存有压力时才清理，且每轮最多清 1 个；最近使用的 App、正在播放音频的 App、MemKeeper 里勾选保护的 App 都不会被清理。\n"
                    @"7. 紧急清理（beta27）：当 vm_pressure_level ≥ 2 或可用内存 ≤ 4% 时，不等超时，直接清理后台最久、未被保护的 App（仍避开最近使用和播放中的 App），避免内存被吃干引发卡死/重启。\n"
                    @"提示：系统关键进程与 SpringBoard 本身不会被清理。"
       forKey:@"footerText"];
    [a addObject:g3];

    PSSpecifier *link = [PSSpecifier preferenceSpecifierNamed:@"应用规则"
                                                       target:self
                                                          set:nil
                                                          get:nil
                                                       detail:NSClassFromString(@"KYAAppsController")
                                                         cell:PSLinkCell
                                                         edit:nil];
    [a addObject:link];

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
        return @([p[@"WhitelistMode"] boolValue]);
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
    BOOL whiteMode = [prefs[@"WhitelistMode"] boolValue];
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
        [time setProperty:@"1" forKey:@"default"];
        [time setProperty:@(UIKeyboardTypeNumberPad) forKey:@"keyboardType"];
        [time setProperty:@"1" forKey:@"placeholder"];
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
        NSString *listKey = [p[@"WhitelistMode"] boolValue] ? @"WhitelistApps" : @"BlacklistApps";
        NSArray *arr = [p[listKey] isKindOfClass:NSArray.class] ? p[listKey] : @[];
        return @([arr containsObject:[key substringFromIndex:9]]);
    }
    if ([key hasPrefix:@"timeout."]) {
        id v = [p[@"Timeouts"] isKindOfClass:NSDictionary.class] ? p[@"Timeouts"][[key substringFromIndex:8]] : nil;
        return v ?: @"1";
    }
    return p[key] ?: [s propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p = [KYAReadPrefs() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [s propertyForKey:@"key"];

    if ([key hasPrefix:@"selected."]) {
        NSString *listKey = [p[@"WhitelistMode"] boolValue] ? @"WhitelistApps" : @"BlacklistApps";
        NSMutableSet *set = [NSMutableSet setWithArray:([p[listKey] isKindOfClass:NSArray.class] ? p[listKey] : @[])];
        NSString *bid = [key substringFromIndex:9];
        if ([value boolValue]) [set addObject:bid]; else [set removeObject:bid];
        p[listKey] = set.allObjects;
    } else if ([key hasPrefix:@"timeout."]) {
        NSMutableDictionary *d = [p[@"Timeouts"] isKindOfClass:NSDictionary.class] ? [p[@"Timeouts"] mutableCopy] : [NSMutableDictionary dictionary];
        double n = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 1;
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



