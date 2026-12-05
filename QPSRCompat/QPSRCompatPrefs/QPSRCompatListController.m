//
//  QPSRCompatListController.m
//  偏好面板：v2.8.3 起彻底禁用 cell 选中，开关改到导航栏按钮。
//
//  演进：
//  - v2.7.1：didSelect 不调 super（说明文字点击异常）。
//  - v2.8.1：PSSwitchCell 换 PSStaticTextCell + 自建 UISwitch（UISwitch 触屏仍崩）。
//  - v2.8.2：去掉 UISwitch，纯文字行 didSelect 翻转（37.log 证明仍崩）。
//  - v2.8.3：37.log 显示 v2.8.2 面板加载并渲染了 toggle row，但点击后连 didSelect
//    第一行日志都没写出就换 PID —— 崩溃在 UIKit 的 cell 选中事件分发阶段
//    （iOS 15 + SettingsRevamp 下 deselectRowAtIndexPath 内部访问 block 当数组）。
//    根治：面板禁止任何 cell 选中（cell.userInteractionEnabled=NO + 不实现 didSelect），
//    开关移到 UINavigationItem.rightBarButtonItem，走导航栏事件通道，完全不碰 tableView 选中。
//

#import <Preferences/PSListController.h>
#import <UIKit/UIKit.h>

static NSString * const QPTogglePrefix = @"启用兼容与诊断";

// Preferences 进程侧的轻量日志（带 PREFS 前缀，与 SpringBoard 侧日志区分）
static void QPPrefsLog(NSString *text) {
    @autoreleasepool {
        NSString *line = [@"PREFS " stringByAppendingFormat:@"%@\n", text];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *paths = @[@"/var/mobile/Library/Caches/QPSRCompat.log",
                           @"/tmp/QPSRCompat.log"];
        for (NSString *p in paths) {
            @try {
                NSFileManager *fm = [NSFileManager defaultManager];
                if (![fm fileExistsAtPath:p]) {
                    [fm createFileAtPath:p contents:nil attributes:nil];
                }
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
                if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
            } @catch (NSException *e) { }
        }
    }
}

static BOOL QPPrefsEnabled(void) {
    BOOL on = YES;
    CFBooleanRef value = (CFBooleanRef)CFPreferencesCopyAppValue(
        CFSTR("Enabled"), CFSTR("com.netskao.qpsrcompat"));
    if (value) {
        on = CFBooleanGetValue(value);
        CFRelease(value);
    }
    return on;
}

static NSString *QPToggleTitle(void) {
    return QPPrefsEnabled()
        ? @"启用兼容与诊断（已开启，点右上角开关切换）"
        : @"启用兼容与诊断（已关闭，点右上角开关切换）";
}

static void QPPrefsSetEnabled(BOOL on) {
    CFPreferencesSetAppValue(CFSTR("Enabled"),
                             on ? kCFBooleanTrue : kCFBooleanFalse,
                             CFSTR("com.netskao.qpsrcompat"));
    Boolean synced = CFPreferencesAppSynchronize(CFSTR("com.netskao.qpsrcompat"));

    NSArray *paths = @[
        @"/var/jb/var/mobile/Library/Preferences/com.netskao.qpsrcompat.plist",
        @"/var/mobile/Library/Preferences/com.netskao.qpsrcompat.plist"
    ];
    for (NSString *p in paths) {
        @try {
            NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:p];
            if (!dict) dict = [NSMutableDictionary dictionary];
            [dict setObject:[NSNumber numberWithBool:on] forKey:@"Enabled"];
            [dict writeToFile:p atomically:YES];
        } @catch (NSException *e) { }
    }
    QPPrefsLog([NSString stringWithFormat:@"nav toggle -> %@ (sync=%d)",
                on ? @"ON" : @"OFF", (int)synced]);
}

@interface QPSRCompatListController : PSListController
@end

@implementation QPSRCompatListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        QPPrefsLog(@"specifiers loaded");
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 导航栏开关：走 UIBarButtonItem 事件通道，与 tableView cell 选中完全无关。
    BOOL on = QPPrefsEnabled();
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:(on ? @"已开启" : @"已关闭")
                                                             style:UIBarButtonItemStylePlain
                                                            target:self
                                                            action:@selector(qpToggleFromNav)];
    self.navigationItem.rightBarButtonItem = item;
    QPPrefsLog([NSString stringWithFormat:@"nav switch shown: %@", on ? @"ON" : @"OFF"]);
}

- (void)qpToggleFromNav {
    BOOL on = !QPPrefsEnabled();
    QPPrefsSetEnabled(on);
    self.navigationItem.rightBarButtonItem.title = (on ? @"已开启" : @"已关闭");
    // 只改可见 cell 的文字，绝不调用 reloadData（避免任何 cell 配置/选中路径）。
    for (UITableViewCell *cell in [self.tableView visibleCells]) {
        NSString *title = [[cell textLabel] text] ?: @"";
        if ([title hasPrefix:QPTogglePrefix]) {
            [[cell textLabel] setText:QPToggleTitle()];
        }
    }
}

// 关键：把每个 cell 的交互彻底关掉，点击不进入 tableView 的选中/取消选中路径
// （iOS 15 + SettingsRevamp 下 deselect/选中内部会把 block 当数组访问而崩溃）。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    [cell setUserInteractionEnabled:NO];
    [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
}

// 只生成普通静态文字 cell；同样关闭交互。
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    [cell setUserInteractionEnabled:NO];
    [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
    NSString *title = [[cell textLabel] text] ?: @"";
    if ([title hasPrefix:QPTogglePrefix]) {
        [[cell textLabel] setText:QPToggleTitle()];
        [cell setAccessoryView:nil];
        QPPrefsLog(@"toggle row rendered (non-interactive)");
    }
    return cell;
}

// 不实现 didSelect：cell 已是 userInteractionEnabled=NO，不会走到这里。
// 即便系统因分组 Cell 意外回调，本控制器也无 didSelect，避免 block-as-array 异常。

@end
