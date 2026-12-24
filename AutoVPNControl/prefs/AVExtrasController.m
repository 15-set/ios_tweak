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

#pragma mark - VPN observation list (read-only)

@interface AVVPNListController : UITableViewController
@property (nonatomic, strong) NSArray *names;
@end

@implementation AVVPNListController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"本机已配置 VPN";
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    UIBarButtonItem *refresh = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                             target:self
                                                                             action:@selector(refreshList)];
    self.navigationItem.rightBarButtonItem = refresh;
    [self loadNames];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.15set.autovpncontrol.refreshvpns"), NULL, NULL, true);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf loadNames];
        [weakSelf.tableView reloadData];
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"com.15set.autovpncontrol.ui.refresh" object:nil];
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
    return @"仅用于查看本机已配置的 VPN，点击不会选择或连接。自动匹配跟随最近在系统中连接过的 VPN。";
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
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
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

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"com.15set.autovpncontrol.ui.refresh" object:nil];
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
