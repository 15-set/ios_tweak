//
//  QPSRCompatListController.m
//  偏好面板：v2.8.5 起为纯只读说明页，插件默认常开。
//
//  演进：
//  - v2.7.1：didSelect 不调 super（说明文字点击异常）。
//  - v2.8.1：PSSwitchCell 换自建 UISwitch（触屏仍崩）。
//  - v2.8.2：去掉 UISwitch，纯文字行 didSelect（选中路径仍崩）。
//  - v2.8.3：关 cell 交互 + 不实现 didSelect；开关移到导航栏（写入后 UI 重绘仍崩）。
//  - v2.8.4：点击只写偏好不更新 UI（点击本身不崩了，但退出设置时 Preferences 仍重启）。
//  - v2.8.5：38/39.log 证明 iOS 15 + SettingsRevamp 下，Preferences 只要发生偏好写入/交互，
//    最终仍会在退出/重载路径触发 block-as-array 崩溃。按用户选择：彻底去掉开关，
//    面板纯只读（不含任何可点控件、不写任何偏好、不实现 didSelect），cell 全关交互；
//    插件默认常开（Tweak 侧 QPEnabled 恒 YES），停用只需卸载插件。
//    跳转逻辑（电池主页放行、%23 权威目标、防粘页、0.35s fire）完全不变。
//

#import <Preferences/PSListController.h>
#import <UIKit/UIKit.h>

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

@interface QPSRCompatListController : PSListController
@end

@implementation QPSRCompatListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        QPPrefsLog(@"specifiers loaded (read-only)");
    }
    return _specifiers;
}

// 所有 cell 关交互 + 无选中样式：点击根本不进入 tableView 的选中/取消选中路径
// （iOS 15 + SettingsRevamp 下该路径会把 block 当数组访问而崩溃）。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    [cell setUserInteractionEnabled:NO];
    [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    [cell setUserInteractionEnabled:NO];
    [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
    return cell;
}

// 不实现 didSelect、不写任何偏好、不放导航栏按钮：
// 本页纯只读，杜绝任何可能触发 Preferences 重载的交互路径。

@end
