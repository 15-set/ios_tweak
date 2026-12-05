//
//  QPSRCompatListController.m
//  偏好面板：v2.8.4 起导航栏按钮只写偏好、不更新任何 UI。
//
//  演进：
//  - v2.7.1：didSelect 不调 super（说明文字点击异常）。
//  - v2.8.1：PSSwitchCell 换 PSStaticTextCell + 自建 UISwitch（UISwitch 触屏仍崩）。
//  - v2.8.2：去掉 UISwitch，纯文字行 didSelect 翻转（选中路径仍崩）。
//  - v2.8.3：cell 全关交互 + 不实现 didSelect；开关移到导航栏按钮（点按钮后仍崩）。
//  - v2.8.4：38.log 证明 v2.8.3 写入已成功（nav toggle -> OFF sync=1，新进程 enabled=NO），
//    崩溃发生在写入之后的 UI 更新（改 rightBarButtonItem.title / 改 cell 文字触发
//    UIKit 重绘，iOS 15 + SettingsRevamp 下又踩 block-as-array）。
//    根治：点击只写偏好 + 打日志，绝不更新任何 UI；按钮标题固定「切换开关」，
//    状态在下次进入页面时由 cellForRow 读取显示。跳转逻辑完全不变。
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
        ? @"启用兼容与诊断（当前已开启，点右上角切换）"
        : @"启用兼容与诊断（当前已关闭，点右上角切换）";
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
    // 标题固定为「切换开关」，绝不根据状态改标题（改 title 会触发导航栏重绘而崩）。
    UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:@"切换开关"
                                                             style:UIBarButtonItemStylePlain
                                                            target:self
                                                            action:@selector(qpToggleFromNav)];
    self.navigationItem.rightBarButtonItem = item;
    QPPrefsLog([NSString stringWithFormat:@"nav switch shown (static), state=%@",
                QPPrefsEnabled() ? @"ON" : @"OFF"]);
}

- (void)qpToggleFromNav {
    BOOL on = !QPPrefsEnabled();
    QPPrefsSetEnabled(on);
    // 关键：写完后立刻返回，绝不改按钮标题、绝不改 cell 文字、绝不 reloadData。
    // 38.log 证明写入成功，崩溃来自写入之后的 UI 更新。
    QPPrefsLog([NSString stringWithFormat:@"nav toggle done, no UI touched -> %@",
                on ? @"ON" : @"OFF"]);
}

// 关键：把每个 cell 的交互彻底关掉，点击不进入 tableView 的选中/取消选中路径
// （iOS 15 + SettingsRevamp 下 deselect/选中内部会把 block 当数组访问而崩溃）。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    [cell setUserInteractionEnabled:NO];
    [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
}

// 只生成普通静态文字 cell；同样关闭交互。状态只在渲染时读取，点击时不更新。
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
