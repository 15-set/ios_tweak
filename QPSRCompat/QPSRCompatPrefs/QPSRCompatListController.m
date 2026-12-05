//
//  QPSRCompatListController.m
//  偏好面板：v2.8.2 起完全不使用任何开关控件，纯靠行点击切换。
//
//  演进：
//  - v2.7.1：didSelect 不调 super，修说明文字点击异常。
//  - v2.8.1：PSSwitchCell 换 PSStaticTextCell + 自建 UISwitch。
//  - v2.8.2：36.log 证明 UISwitch 触屏事件本身就会让 Preferences 崩
//    （PREFS custom switch attached 有写，但 custom toggle 永远不写），
//    说明崩溃发生在 UISwitch 事件分发内部，未进入我们的 action。
//    现在连 UISwitch 都不用：只保留一行静态文字，显示当前状态，
//    点这一行由本控制器的 didSelect 直接读写偏好，全程不调 super。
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
        ? @"启用兼容与诊断（已开启，点此关闭）"
        : @"启用兼容与诊断（已关闭，点此开启）";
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

    QPPrefsLog([NSString stringWithFormat:@"custom toggle row -> %@ (sync=%d)",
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

// 只生成普通静态文字 cell，不挂任何 UIControl / accessoryView。
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    NSString *title = [[cell textLabel] text] ?: @"";
    if ([title hasPrefix:QPTogglePrefix]) {
        [[cell textLabel] setText:QPToggleTitle()];
        [cell setAccessoryView:nil];
        [cell setSelectionStyle:UITableViewCellSelectionStyleDefault];
        QPPrefsLog(@"toggle row rendered");
    }
    return cell;
}

// 本面板没有需要父类导航的 cell，永远不调用 super。
// 点开关那一行时，由本控制器直接翻转偏好并刷新文字。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    QPPrefsLog([NSString stringWithFormat:@"didSelect section=%ld row=%ld (skip super, no UIControl)",
                (long)indexPath.section, (long)indexPath.row]);

    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    NSString *title = [[cell textLabel] text] ?: @"";
    if ([title hasPrefix:QPTogglePrefix]) {
        BOOL on = !QPPrefsEnabled();
        QPPrefsSetEnabled(on);
        [[cell textLabel] setText:QPToggleTitle()];
    }
}

@end
