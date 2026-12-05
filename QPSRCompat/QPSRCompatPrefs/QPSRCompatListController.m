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

// v2.7.1 修复「点面板任意位置闪退」：
// 本面板只有一个开关（PSSwitchCell 由 UISwitch 自身处理 valueChanged，不依赖 didSelect）
// 和一段纯文字说明，没有任何需要导航/执行 action 的 cell。
// iOS 15 的 PSListController 默认 didSelectRowAtIndexPath: 会对没有 action 的
// PSGroupCell / 纯文字 cell 错误地把内部 block 当数组访问，抛
//   -[__NSMallocBlock__ objectAtIndex:]: unrecognized selector
// （34.log pid=88446 section=0 row=0 命中）。该异常在 UIKit 深层抛出，
// 旧版 @try/@catch 虽抓到但页面状态已损坏，随后点开关/返回/任意处都闪退。
// 既然本面板无需父类导航，一律不调用 super，只取消高亮，从根上避开这个系统 bug。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    QPPrefsLog([NSString stringWithFormat:@"didSelect section=%ld row=%ld (skip super, no action cell)",
                (long)indexPath.section, (long)indexPath.row]);
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
}

@end
