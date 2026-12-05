//
//  QPSRCompatListController.m
//  偏好面板：渲染 Resources/Root.plist 里的开关。
//  开关由 PSSwitchCell 通过 defaults(com.netskao.qpsrcompat)/key(Enabled) 读写，
//  和 Tweak.x 里的 QPEnabled() 使用同一个域，无需额外同步。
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
        QPPrefsLog(@"specifiers loaded");
    }
    return _specifiers;
}

// 修复 iOS 15 点击面板里纯文字/分组 cell 导致「设置」闪退：
// PSListController 默认 didSelect 对没有 action 的 specifier 仍走导航/执行流程，
// PSStaticTextCell / PSGroupCell 这类 cell 没有绑定 action 时会抛异常。
// 这里保留父类正常行为（开关照常响应），但捕获异常并取消高亮，避免整页闪退。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    QPPrefsLog([NSString stringWithFormat:@"didSelect section=%ld row=%ld",
                (long)indexPath.section, (long)indexPath.row]);
    @try {
        [super tableView:tableView didSelectRowAtIndexPath:indexPath];
        QPPrefsLog(@"didSelect super OK");
    } @catch (NSException *exception) {
        QPPrefsLog([NSString stringWithFormat:@"didSelect EXCEPTION caught: %@", exception]);
        [tableView deselectRowAtIndexPath:indexPath animated:NO];
    }
}

@end
