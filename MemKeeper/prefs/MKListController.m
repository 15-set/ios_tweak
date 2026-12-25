#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#include <sys/stat.h>

static NSString * const kMKDomain = @"com.15set.memkeeper";
static NSString * const kMKStatusName = @"com.15set.memkeeper.status.plist";

static NSArray<NSString *> *MKStorageDirs(void) {
    return @[@"/var/mobile/Library/Preferences",
             @"/var/tmp",
             @"/var/jb/var/tmp",
             @"/var/jb/tmp"];
}

static NSDictionary *MKReadNewestPlist(NSString *name, NSTimeInterval *outMtime, NSString **outPath) {
    NSDictionary *best = nil;
    NSString *bestPath = nil;
    NSTimeInterval bestMtime = 0;
    for (NSString *dir in MKStorageDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) != 0) continue;
        NSTimeInterval mtime = (NSTimeInterval)st.st_mtimespec.tv_sec + (NSTimeInterval)st.st_mtimespec.tv_nsec / 1e9;
        if (best && mtime <= bestMtime) continue;
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![dict isKindOfClass:[NSDictionary class]]) continue;
        best = dict;
        bestPath = path;
        bestMtime = mtime;
    }
    if (outMtime) *outMtime = bestMtime;
    if (outPath) *outPath = bestPath;
    return best;
}

@interface MKListController : PSListController
@property (nonatomic, strong) NSTimer *statusTimer;
@property (nonatomic, copy) NSString *lastStatusText;
@end

@implementation MKListController

- (NSArray *)specifiers {
    NSArray *specifiers = [self valueForKey:@"_specifiers"];
    if (!specifiers) {
        specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self] ?: @[];
        [self setValue:specifiers forKey:@"_specifiers"];
    }
    return specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"MemKeeper";
    self.lastStatusText = @"";
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadSpecifiers];
    [self updateStatus];
    [self.statusTimer invalidate];
    self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                       target:self
                                                     selector:@selector(statusTimerFired:)
                                                     userInfo:nil
                                                      repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.statusTimer invalidate];
    self.statusTimer = nil;
}

- (void)statusTimerFired:(NSTimer *)timer {
    (void)timer;
    [self updateStatus];
}

- (id)readPreferenceObject:(NSString *)key {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kMKDomain);
    if (!value) return nil;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"];
    id fallback = specifier.properties[@"default"];
    if (!key) return fallback;
    id value = [self readPreferenceObject:key];
    return value ?: fallback;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = specifier.properties[@"key"];
    if (!key || !value) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kMKDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMKDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.changed"), NULL, NULL, true);
}

- (PSSpecifier *)specifierForID:(NSString *)identifier {
    for (PSSpecifier *spec in [self specifiers]) {
        if ([[spec propertyForKey:@"id"] isEqual:identifier]) return spec;
    }
    return nil;
}

- (NSString *)appNameForBundle:(NSString *)bundle installed:(NSArray *)installed {
    for (NSDictionary *app in installed) {
        if ([app isKindOfClass:[NSDictionary class]] && [app[@"id"] isEqual:bundle]) {
            id name = app[@"name"];
            return [name isKindOfClass:[NSString class]] && [name length] ? name : bundle;
        }
    }
    return bundle;
}

- (id)readProtectSummary:(PSSpecifier *)specifier {
    (void)specifier;
    BOOL allApps = [[self readPreferenceObject:@"allApps"] boolValue];
    if (allApps) return @"保护所有非系统 App";
    id apps = [self readPreferenceObject:@"protectApps"];
    if (![apps isKindOfClass:[NSArray class]] || ![(NSArray *)apps count]) return @"未选择（不会保护任何 App）";
    NSArray *installed = [self readPreferenceObject:@"installedApps"];
    if (![installed isKindOfClass:[NSArray class]]) installed = @[];
    NSMutableArray *names = [NSMutableArray array];
    for (NSString *bundle in (NSArray *)apps) {
        if (![bundle isKindOfClass:[NSString class]]) continue;
        [names addObject:[self appNameForBundle:bundle installed:installed]];
    }
    if (names.count <= 3) return [NSString stringWithFormat:@"%lu 个：%@", (unsigned long)names.count,
                                  [names componentsJoinedByString:@"、"]];
    return [NSString stringWithFormat:@"%lu 个：%@ 等", (unsigned long)names.count,
            [[names subarrayWithRange:NSMakeRange(0, 3)] componentsJoinedByString:@"、"]];
}

- (NSString *)statusText {
    NSTimeInterval mtime = 0;
    NSString *path = nil;
    NSDictionary *st = MKReadNewestPlist(kMKStatusName, &mtime, &path);
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!st) {
        return @"守护进程：未连接（没有找到状态文件）\n"
                "请确认已安装本插件并注销过 SpringBoard；若刚安装，首次建议重启一次手机再回来查看。";
    }
    if (now - mtime > 15.0) {
        return [NSString stringWithFormat:@"守护进程：未连接（状态文件已过期 %.0f 秒）\n上次来源：%@",
                now - mtime, path ?: @"?"];
    }
    BOOL enabled = [st[@"enabled"] boolValue];
    int band = [st[@"band"] intValue];
    int targetCount = [st[@"targetCount"] intValue];
    int appliedCount = [st[@"appliedCount"] intValue];
    int critBase = [st[@"critBase"] intValue];
    int critOrig = [st[@"critOrig"] intValue];
    int critDef = [st[@"critDef"] intValue];
    int critEff = [st[@"critEffective"] intValue];
    int pressure = [st[@"pressure"] intValue];
    int vmLevel = [st[@"vmPressureLevel"] intValue];
    int memLevel = [st[@"memLevel"] intValue];
    int freeMB = [st[@"freeMB"] intValue];
    int uptime = (int)[st[@"uptime"] doubleValue];
    BOOL critModified = [st[@"critModified"] boolValue];
    NSString *version = [st[@"version"] isKindOfClass:[NSString class]] ? st[@"version"] : @"?";
    NSString *cfgSource = [st[@"cfgSource"] isKindOfClass:[NSString class]] ? st[@"cfgSource"] : @"?";

    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"守护进程：已连接 v%@（运行 %d 分 %d 秒）\n", version, uptime / 60, uptime % 60];
    [text appendFormat:@"状态：%@ · 保护档位 %d · 目标 %d 个 · 已生效 %d 个\n",
     enabled ? @"已启用" : @"未启用", band, targetCount, appliedCount];
    if (critModified) {
        [text appendFormat:@"清理阈值：已放宽（原 %d → 当前 %d 页；默认 %d 页，当前生效 %d 页）\n",
         critOrig, critBase, critDef, critEff];
    } else {
        [text appendFormat:@"清理阈值：系统默认（当前 %d 页 / 生效 %d 页）\n", critBase, critEff];
    }
    [text appendFormat:@"内存压力：vm_pressure_level %d · memorystatus_level %d · 压力阈值 %d 页 · 可用约 %d MB\n",
     vmLevel, memLevel, pressure, freeMB];
    [text appendFormat:@"配置来源：%@", cfgSource];
    return text;
}

- (void)updateStatus {
    NSString *text = [self statusText];
    PSSpecifier *group = [self specifierForID:@"statusGroup"];
    if (group) {
        NSString *old = [group propertyForKey:@"footerText"];
        if (![text isEqualToString:old]) [group setProperty:text forKey:@"footerText"];
    }
    PSSpecifier *countSpec = [self specifierForID:@"protectCount"];
    if (countSpec) {
        NSString *summary = [self readProtectSummary:countSpec];
        NSString *oldValue = [countSpec propertyForKey:@"mkSummary"];
        if (![summary isEqualToString:oldValue]) {
            [countSpec setProperty:summary forKey:@"mkSummary"];
            [self reloadSpecifier:countSpec animated:NO];
        }
    }
    if (![text isEqualToString:self.lastStatusText]) {
        self.lastStatusText = text;
        if (group) [self reloadSpecifier:group animated:NO];
        [self.table reloadData];
    }
}

- (void)openProtectList {
    Class cls = NSClassFromString(@"MKAppListController");
    if (!cls) {
        [self showMessage:@"App 列表控制器未加载"];
        return;
    }
    UIViewController *controller = [[cls alloc] init];
    [self.navigationController pushViewController:controller animated:YES];
}

- (void)refreshApps {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.refreshapps"), NULL, NULL, true);
    [self showMessage:@"已请求刷新 App 列表。回到桌面等几秒后再重新进入本页即可看到最新列表。"];
}

- (void)openLog {
    Class cls = NSClassFromString(@"MKLogController");
    if (!cls) {
        [self showMessage:@"日志控制器未加载"];
        return;
    }
    UIViewController *controller = [[cls alloc] init];
    [self.navigationController pushViewController:controller animated:YES];
}

- (void)resetAll {
    NSArray *keys = @[@"enabled", @"allApps", @"strongBand", @"criticalPercent", @"protectApps"];
    for (NSString *key in keys) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, (__bridge CFStringRef)kMKDomain);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMKDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.changed"), NULL, NULL, true);
    [self reloadSpecifiers];
    [self updateStatus];
    [self showMessage:@"已还原全部设置（App 列表、日志与状态文件保留）。"];
}

- (void)respringNow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.memkeeper.respring"), NULL, NULL, true);
    [self showMessage:@"正在注销 SpringBoard…"];
}

- (void)showMessage:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"MemKeeper"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
