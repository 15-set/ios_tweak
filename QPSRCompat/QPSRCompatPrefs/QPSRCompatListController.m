//
//  QPSRCompatListController.m
//  偏好面板：v2.8.1 起不再使用 PSSwitchCell。
//
//  iOS 15 + SettingsRevamp 环境下，PSSwitchCell / PSListController 的
//  didSelectRowAtIndexPath: 内部会把 block 当数组访问，抛
//  -[__NSMallocBlock__ objectAtIndex:]: unrecognized selector，
//  面板随后点任意位置都闪退。v2.7.1 跳过 super 只解决了「使用说明」分组点击，
//  开关本身的 cell 构造/绑定仍然走系统 PSSwitchCell 路径，35.log 仍有闪退。
//
//  v2.8.1 改为：Root.plist 里用 PSStaticTextCell 占位，控制器自己在 cell 上挂
//  UISwitch，自己读写 com.netskao.qpsrcompat / Enabled。这样不经过
//  PSSwitchCell，也不调用 didSelect super，开关外观和原设置项一致。
//

#import <Preferences/PSListController.h>
#import <UIKit/UIKit.h>

#if __has_feature(objc_arc)
#define QP_AUTORELEASE(x) (x)
#else
#define QP_AUTORELEASE(x) [(x) autorelease]
#endif

static NSInteger const QPCustomSwitchTag = 918273;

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

static void QPPrefsWriteFallback(BOOL on) {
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

// 自定义开关：super 只负责生成普通 cell，UISwitch 由本控制器完全接管，
// 不触发 PSSwitchCell 的任何 valueChanged/specifier 绑定逻辑。
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [super tableView:tableView cellForRowAtIndexPath:indexPath];
    if ([[[cell textLabel] text] isEqualToString:@"启用兼容与诊断"]) {
        UISwitch *sw = (UISwitch *)[cell viewWithTag:QPCustomSwitchTag];
        if (!sw) {
            sw = QP_AUTORELEASE([[UISwitch alloc] initWithFrame:CGRectZero]);
            [sw setTag:QPCustomSwitchTag];
            [sw addTarget:self
                   action:@selector(qpCustomSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
            [cell setAccessoryView:sw];
            QPPrefsLog(@"custom switch attached");
        }
        [sw setOn:QPPrefsEnabled() animated:NO];
        [cell setSelectionStyle:UITableViewCellSelectionStyleNone];
    } else if ([[cell accessoryView] tag] == QPCustomSwitchTag) {
        // cell 复用时别把开关带到说明/日志分组上
        [cell setAccessoryView:nil];
    }
    return cell;
}

- (void)qpCustomSwitchChanged:(UISwitch *)sender {
    BOOL on = [sender isOn];
    CFPreferencesSetAppValue(CFSTR("Enabled"),
                             on ? kCFBooleanTrue : kCFBooleanFalse,
                             CFSTR("com.netskao.qpsrcompat"));
    Boolean synced = CFPreferencesAppSynchronize(CFSTR("com.netskao.qpsrcompat"));
    QPPrefsWriteFallback(on);
    QPPrefsLog([NSString stringWithFormat:@"custom toggle -> %@ (sync=%d)",
                on ? @"ON" : @"OFF", (int)synced]);
}

// 本面板没有需要导航/执行 action 的 cell，永远不调用 super，
// 从根上避开 iOS 15 PSListController 的 didSelect 异常。
// 点开关所在行时由本控制器翻转 UISwitch，行为与点开关一致。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    if ([[[cell textLabel] text] isEqualToString:@"启用兼容与诊断"]) {
        UISwitch *sw = (UISwitch *)[cell viewWithTag:QPCustomSwitchTag];
        if (sw) {
            [sw setOn:![sw isOn] animated:YES];
            [sw sendActionsForControlEvents:UIControlEventValueChanged];
            return;
        }
    }
    QPPrefsLog([NSString stringWithFormat:@"didSelect section=%ld row=%ld (skip super, no action cell)",
                (long)indexPath.section, (long)indexPath.row]);
}

@end
