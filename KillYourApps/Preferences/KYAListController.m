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
    [g1 setProperty:@"关闭后，所有内存清理与夜间保护停止。" forKey:@"footerText"];
    [a addObject:g1];
    [a addObject:sw(@"总开关", @"Enabled", @YES)];

    PSSpecifier *g2 = [PSSpecifier groupSpecifierWithName:@"保护名单"];
    [g2 setProperty:@"名单里的 App 永远不会被本插件清理（内存清理、紧急清理、夜间充电保护都不会）。" forKey:@"footerText"];
    [a addObject:g2];
    PSSpecifier *protectedLink = [PSSpecifier preferenceSpecifierNamed:@"保后台名单"
                                                                  target:self
                                                                     set:nil
                                                                     get:nil
                                                                  detail:NSClassFromString(@"KYAProtectedAppsController")
                                                                    cell:PSLinkCell
                                                                    edit:nil];
    [a addObject:protectedLink];

    PSSpecifier *g3 = [PSSpecifier groupSpecifierWithName:@"内存清理"];
    [g3 setProperty:@"只有空闲+可回收内存 ≤ 压力阈值，或系统压力等级 ≥ urgent(2) 时才清理后台：每轮最多清 1 个，从后台最久的开始。\n"
                    @"保留最近使用 App、播放音频的 App、保后台名单会豁免；普通清理由 30 秒冷却，不会连续秒杀。\n"
                    @"蓝色数字可直接点按修改。默认阈值 150MB、至少后台 60 秒。" forKey:@"footerText"];
    [a addObject:g3];
    [a addObject:ed(@"压力阈值（可用内存 MB）", @"MemoryGateMB", @"150")];
    [a addObject:ed(@"清理前至少后台（秒）", @"MemoryMinAgeSec", @"60")];
    [a addObject:ed(@"保留最近使用 App 数", @"KeepRecentCount", @"2")];
    [a addObject:sw(@"播放音频的 App 不清理", @"SkipNowPlaying", @YES)];

    PSSpecifier *g4 = [PSSpecifier groupSpecifierWithName:@"紧急清理"];
    [g4 setProperty:@"压力等级 ≥ 设定值，或空闲+可回收内存 ≤ 设定 MB 时进入紧急状态：可无视“保留最近使用”限制，直接清理后台最久、且不在保后台名单的 App（播放中仍豁免）。\n"
                    @"默认：等级 ≥ 2、可用 ≤ 80MB。每轮最多清 1 个；紧急清理也要求 App 至少后台 30 秒，且两次清理间隔 ≥ 10 秒。" forKey:@"footerText"];
    [a addObject:g4];
    [a addObject:sw(@"启用紧急清理", @"EmergencyClean", @YES)];
    [a addObject:ed(@"触发：压力等级 ≥", @"EmergencyVmLevel", @"2")];
    [a addObject:ed(@"触发：可用内存 ≤ MB", @"EmergencyMB", @"80")];

    PSSpecifier *gNight = [PSSpecifier groupSpecifierWithName:@"夜间充电保护"];
    [gNight setProperty:@"开启后，在时间窗口内且正在充电时：不看内存阈值，每 15 秒一轮，把后台时间达到“夜间超时”的可清理 App 清掉（保后台名单默认豁免，可用下一行开关调整；最近使用 / 播放中仍豁免）。\n"
                    @"用于防止夜间充电时系统频繁唤醒 App 造成内存堆积、重启。默认 23:00–07:00、超时 1 分钟。\n"
                    @"时间/超时等蓝色数字可直接点按修改。" forKey:@"footerText"];
    [a addObject:gNight];
    [a addObject:sw(@"启用夜间充电保护", @"NightChargeGuard", @NO)];
    [a addObject:sw(@"夜间也清理保后台名单", @"NightCleanProtected", @NO)];
    [a addObject:ed(@"开始时间（0–23 点）", @"NightStartHour", @"23")];
    [a addObject:ed(@"结束时间（0–23 点）", @"NightEndHour", @"7")];
    [a addObject:ed(@"夜间后台超时（分钟）", @"NightTimeoutMin", @"1")];

    PSSpecifier *g5 = [PSSpecifier groupSpecifierWithName:@"使用说明"];
    [g5 setProperty:@"1. 打开总开关。\n"
                    @"2. 进「保后台名单」勾选要一直保的 App。\n"
                    @"3. 不再按时间杀后台：只有内存快耗尽（压力阈值）或进入紧急阈值时，才清后台最久未用的 1 个。\n"
                    @"4. 夜间充电保护开启后，在时间段内且充电时，后台超过“夜间超时”的 App 会被清掉。\n"
                    @"5. 最近使用、播放音频、保后台名单会豁免；系统关键进程不会被清理。" forKey:@"footerText"];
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
