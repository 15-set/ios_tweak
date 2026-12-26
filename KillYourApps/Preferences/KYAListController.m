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

static NSArray *KYATrimSelections(NSDictionary *p) {
    id value=p[@"TrimEnabledApps"];
    if ([value isKindOfClass:NSArray.class]) return value;
    NSMutableArray *legacy=[NSMutableArray array];
    if ([p[@"TrimDY"] boolValue]) [legacy addObject:@"com.ss.iphone.ugc.aweme.lite"];
    if ([p[@"TrimQQ"] boolValue]) [legacy addObject:@"com.tencent.mqq"];
    return legacy;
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

    PSSpecifier *g1 = [PSSpecifier groupSpecifierWithName:@"系统托管"];
    [g1 setProperty:@"后台挂起和内存回收由 iOS 管理。插件仅在夜间充电规则生效时结束 App。总开关同时控制内存归还和夜间清理。" forKey:@"footerText"];
    [a addObject:g1];
    [a addObject:sw(@"总开关", @"Enabled", @YES)];

    PSSpecifier *trim=[PSSpecifier groupSpecifierWithName:@"空闲内存归还"];
    [trim setProperty:@"仅近期收到系统内存警告、前台使用满 20 秒后才尝试。切回过快则跳过，每个进程最多每 10 分钟一次，不清页面缓存。新安装 App 会出现在列表；要让它获得注入，请重新安装/升级本插件。" forKey:@"footerText"];
    [a addObject:trim];
    PSSpecifier *trimLink=[PSSpecifier preferenceSpecifierNamed:@"选择要归还内存的 App"
                                                          target:self
                                                             set:nil
                                                             get:nil
                                                          detail:NSClassFromString(@"KYATrimAppsController")
                                                            cell:PSLinkCell
                                                            edit:nil];
    [a addObject:trimLink];
    PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"保护名单"];
    [g2 setProperty:@"名单仅保护夜间清理，不影响系统回收。开启“夜间也清理保后台名单”后，名单不再豁免。" forKey:@"footerText"];
    [a addObject:g2];
    PSSpecifier *protectedLink = [PSSpecifier preferenceSpecifierNamed:@"保后台名单"
                                                                  target:self
                                                                     set:nil
                                                                     get:nil
                                                                  detail:NSClassFromString(@"KYAProtectedAppsController")
                                                                    cell:PSLinkCell
                                                                    edit:nil];
    [a addObject:protectedLink];

    PSSpecifier *gNight = [PSSpecifier groupSpecifierWithName:@"夜间充电保护"];
    [gNight setProperty:@"只在指定时段且接入电源时开始计时，每 30 秒最多清理一个超时 App。起止时间相同则停用。最近使用仅统计本轮夜间充电期间观察到的前台 App（0–5 个）。蓝色数字可点按修改。" forKey:@"footerText"];
    [a addObject:gNight];
    [a addObject:sw(@"启用夜间充电保护", @"NightChargeGuard", @NO)];
    [a addObject:sw(@"夜间也清理保后台名单", @"NightCleanProtected", @NO)];
    [a addObject:ed(@"开始时间（0–23 点）", @"NightStartHour", @"23")];
    [a addObject:ed(@"结束时间（0–23 点）", @"NightEndHour", @"7")];
    [a addObject:ed(@"夜间后台超时（分钟）", @"NightTimeoutMin", @"1")];

    PSSpecifier *gPressure = [PSSpecifier groupSpecifierWithName:@"白天内存压力保护"];
    [gPressure setProperty:@"独立于夜间规则，默认关闭。可用内存连续两次低于预警阈值，或 VM 达到 urgent 时进入保护；严重阈值立即触发。每次最多结束一个后台 App，至少后台 60 秒；普通间隔 30 秒、紧急间隔 10 秒。恢复阈值需连续三次满足后退出。结束 App 会丢失后台状态并可能冷启动。" forKey:@"footerText"];
    [a addObject:gPressure];
    [a addObject:sw(@"启用白天内存压力保护", @"PressureGuard", @NO)];
    [a addObject:ed(@"预警阈值（可用内存 MB）", @"PressureWarnMB", @"250")];
    [a addObject:ed(@"紧急阈值（可用内存 MB）", @"PressureEmergencyMB", @"100")];
    [a addObject:ed(@"恢复阈值（可用内存 MB）", @"PressureResumeMB", @"350")];

    [a addObject:ed(@"保留最近使用 App 数", @"KeepRecentCount", @"2")];
    [a addObject:sw(@"播放音频的 App 不清理", @"SkipNowPlaying", @YES)];

    _specifiers = [a copy];
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)s {
    NSDictionary *p = KYAReadPrefs();
    NSString *key = [s propertyForKey:@"key"];
    if ([key isEqualToString:@"Enabled"]) {
        return p[@"Enabled"] ? @([p[@"Enabled"] boolValue]) : @YES;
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
    self.title = @"保后台名单";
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
    PSSpecifier *head=[PSSpecifier groupSpecifierWithName:[NSString stringWithFormat:@"保后台名单（已选 %@ 个）", @([self selectedProtectedApps].count)]];
    [head setProperty:@"勾选的 App 默认豁免夜间清理，不能阻止 iOS 回收。" forKey:@"footerText"];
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

#pragma mark - generic trim app selection

@interface KYATrimAppsController : PSListController <UISearchBarDelegate>
@property(nonatomic,strong) UISearchBar *trimSearchBar;
@property(nonatomic,copy) NSArray *trimApps;
@property(nonatomic,copy) NSString *trimQuery;
@end

@implementation KYATrimAppsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title=@"选择要归还内存的 App";
    self.trimSearchBar=[[UISearchBar alloc] initWithFrame:CGRectMake(0,0,self.view.bounds.size.width,44)];
    self.trimSearchBar.autoresizingMask=UIViewAutoresizingFlexibleWidth;
    self.trimSearchBar.placeholder=@"搜索名称或 Bundle ID";
    self.trimSearchBar.searchBarStyle=UISearchBarStyleMinimal;
    self.trimSearchBar.delegate=self;
    [self.table setTableHeaderView:self.trimSearchBar];
    self.trimApps=KYAInstalledApps();
}

- (NSArray *)selectedTrimApps {
    NSDictionary *p=KYAReadPrefs();
    return KYATrimSelections(p);
}

- (NSArray *)filteredTrimApps {
    NSString *q=[self.trimQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!q.length) return self.trimApps;
    NSPredicate *pred=[NSPredicate predicateWithBlock:^BOOL(NSDictionary *app, NSDictionary *bindings) {
        return [app[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch].location!=NSNotFound ||
               [app[@"id"] rangeOfString:q options:NSCaseInsensitiveSearch].location!=NSNotFound;
    }];
    return [self.trimApps filteredArrayUsingPredicate:pred];
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    if (!self.trimApps) self.trimApps=KYAInstalledApps();
    NSArray *selected=[self selectedTrimApps];
    PSSpecifier *head=[PSSpecifier groupSpecifierWithName:[NSString stringWithFormat:@"已选择 %@ 个 App",@(selected.count)]];
    [head setProperty:@"勾选后仅在系统近期发出内存警告且 App 前台使用满 20 秒时尝试归还。修改勾选后重新启动该 App 生效；新 App 安装后需重新安装插件以更新注入名单。" forKey:@"footerText"];
    NSMutableArray *a=[NSMutableArray arrayWithObject:head];
    for (NSDictionary *app in [self filteredTrimApps]) {
        NSString *bid=app[@"id"], *name=app[@"name"];
        if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
        PSSpecifier *row=[PSSpecifier preferenceSpecifierNamed:name ?: bid target:self
                                                            set:@selector(setTrimValue:specifier:)
                                                            get:@selector(readTrimValue:)
                                                         detail:nil cell:PSSwitchCell edit:nil];
        [row setProperty:bid forKey:@"trimBundleID"];
        [a addObject:row];
    }
    _specifiers=[a copy];
    return _specifiers;
}

- (id)readTrimValue:(PSSpecifier *)s {
    return @([[self selectedTrimApps] containsObject:[s propertyForKey:@"trimBundleID"]]);
}

- (void)setTrimValue:(id)value specifier:(PSSpecifier *)s {
    NSMutableDictionary *p=[KYAReadPrefs() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableSet *set=[NSMutableSet setWithArray:KYATrimSelections(p)];
    NSString *bid=[s propertyForKey:@"trimBundleID"];
    if ([value boolValue]) [set addObject:bid]; else [set removeObject:bid];
    p[@"TrimEnabledApps"]=[[set allObjects] sortedArrayUsingSelector:@selector(compare:)];
    [p writeToFile:kKYAPlist atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),CFSTR("com.king.killyourapps/ReloadPrefs"),NULL,NULL,YES);
    _specifiers=nil;
    [self reloadSpecifiers];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)text {
    (void)searchBar;
    self.trimQuery=text ?: @"";
    _specifiers=nil;
    [self reloadSpecifiers];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar { [searchBar resignFirstResponder]; }

@end
