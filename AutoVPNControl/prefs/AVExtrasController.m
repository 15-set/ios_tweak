#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString * const kAVPrefDomain = @"com.15set.autovpncontrol";
static NSString * const kAVLogFile = @"/var/mobile/Library/Preferences/com.15set.autovpncontrol.log";

static id AVReadPrefObject(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVPrefDomain);
    if (!value) return nil;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result;
}

static void AVWritePrefObject(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kAVPrefDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVPrefDomain);
}

static NSString *AVSelectedVPNName(void) {
    id autoValue = AVReadPrefObject(@"autoMatchRecentVPN");
    BOOL autoMatch = autoValue ? [autoValue boolValue] : YES;
    if (autoMatch) {
        id recent = AVReadPrefObject(@"lastConnectedVPN");
        if ([recent isKindOfClass:[NSString class]] && [recent length]) return recent;
    }
    id value = AVReadPrefObject(@"selectedVPN");
    if ([value isKindOfClass:[NSString class]] && [value length]) return value;
    return @"LightXtreme VPN";
}

#pragma mark - VPN selection list

@interface AVVPNListController : UITableViewController
@property (nonatomic, strong) NSArray *names;
@property (nonatomic, copy) NSString *selected;
@end

@implementation AVVPNListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"选择已配置的 VPN";
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(refreshList)];
    self.navigationItem.rightBarButtonItem = refresh;
    self.selected = AVSelectedVPNName();
    [self loadNames];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.autovpncontrol.refreshvpns"), NULL, NULL, true);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf loadNames];
        [weakSelf.tableView reloadData];
    });
}

- (void)loadNames {
    id stored = AVReadPrefObject(@"availableVPNs");
    NSMutableArray *list = [NSMutableArray array];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)stored) {
            if ([item isKindOfClass:[NSString class]] && [item length] && ![list containsObject:item])
                [list addObject:item];
        }
    }
    if (!list.count) {
        NSString *configured = AVSelectedVPNName();
        if (configured.length) [list addObject:configured];
    }
    self.names = list;
}

- (void)refreshList {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.autovpncontrol.refreshvpns"), NULL, NULL, true);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf loadNames];
        [weakSelf.tableView reloadData];
    });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.names.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (!self.names.count)
        return @"未读取到 VPN 配置。请确认系统“设置 → VPN”中已有配置，然后返回桌面等待几秒，再回来点右上角刷新。";
    return @"列表来自 SpringBoard 当前枚举到的 VPN 配置。默认自动匹配最近连接过的 VPN；在这里手动选择会同时更新当前匹配。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"AVVPNCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cellID];
        cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    }
    NSString *name = indexPath.row < (NSInteger)self.names.count ? self.names[indexPath.row] : @"";
    cell.textLabel.text = name;
    cell.accessoryType = [name isEqualToString:self.selected] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.row >= (NSInteger)self.names.count) return;
    NSString *name = self.names[indexPath.row];
    self.selected = name;
    AVWritePrefObject(@"selectedVPN", name);
    AVWritePrefObject(@"lastConnectedVPN", name);
    [self.tableView reloadData];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self.navigationController popViewControllerAnimated:YES];
    });
}

@end

#pragma mark - Log viewer

@interface AVLogViewController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@end

@implementation AVLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"运行日志";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.editable = NO;
    self.textView.selectable = YES;
    self.textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.textView.textColor = [UIColor labelColor];
    self.textView.backgroundColor = [UIColor systemBackgroundColor];
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    self.textView.text = @"正在读取…";
    [self.view addSubview:self.textView];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                                           target:self
                                                                                           action:@selector(reloadLog)];
    [self reloadLog];
}

- (void)reloadLog {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.autovpncontrol.dumplog"), NULL, NULL, true);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf displayLog];
    });
}

- (void)displayLog {
    NSString *text = [NSString stringWithContentsOfFile:kAVLogFile encoding:NSUTF8StringEncoding error:NULL];
    if (!text.length) {
        id tail = AVReadPrefObject(@"logTail");
        NSMutableArray *lines = [NSMutableArray array];
        if ([tail isKindOfClass:[NSArray class]]) {
            for (id line in (NSArray *)tail) {
                if ([line isKindOfClass:[NSString class]]) [lines addObject:line];
            }
        }
        text = [lines componentsJoinedByString:@"\n"];
    }
    if (!text.length)
        text = @"暂无日志。请确认插件已启用、已注销 SpringBoard，并在本页点右上角刷新。";
    self.textView.text = text;
    if (text.length > 1) {
        NSRange end = NSMakeRange(text.length - 1, 1);
        [self.textView scrollRangeToVisible:end];
    }
}

@end
