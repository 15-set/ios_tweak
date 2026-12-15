// FolderCornerPrefs —— 桌面图标/文件夹圆角控制面板
//
// 为什么这样改（实证）：SnowBoard 把圆角画进图片像素
//   (createRoundedCornerPath + UIGraphicsBeginImageContext -> 生成圆角图再 set)，
//   圆角不在 layer.cornerRadius 上。改 layer 无效。
// SnowBoard 画圆角读的真相源 = com.spark.snowboardprefs / CustomCornerRadius。
// 本面板滑块直接写这个 key（并写 Enabled=YES 确保生效）：
//   - 用户调滑块 -> SnowBoard 按新值重画圆角图 -> 桌面圆角真的变
//   - 不注入 SpringBoard、不 hook 私有函数 -> 零 PAC/黑屏风险
//   - SnowBoard 自带真实 plist 回退 -> 清缓存后仍生效
//
// 真相源 key（SnowBoard 二进制实证存在）：
//   CustomCornerRadius          : double 圆角弧度（本滑块，0-60，默认27）
//   CustomCornerRadiusEnabled   : bool   自定义圆角总开关（本面板确保 YES）
//   ForceCustomCornerRadius     : bool   强制覆盖系统默认圆角（本面板确保 YES）

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

// Theos SDK 无 Preferences.framework 头文件：前向声明所需类，运行时由设置进程解析。
@interface PSListController : UITableViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

#define SB_DOMAIN   @"com.spark.snowboardprefs"
#define SB_KEY_R    @"CustomCornerRadius"
#define SB_KEY_EN   @"CustomCornerRadiusEnabled"
#define SB_KEY_F    @"ForceCustomCornerRadius"

@interface FolderCornerRootListController : PSListController
@end

@implementation FolderCornerRootListController {
    NSArray *_fcSpecifiers;  // 自有 ivar，不依赖 PSListController 私有 ivar 布局
}

- (NSArray *)specifiers {
    if (!_fcSpecifiers) {
        _fcSpecifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _fcSpecifiers;
}

// 面板一出现就确保 SnowBoard 的自定义圆角三个开关打开，
// 否则只写 CustomCornerRadius 也不会被 SnowBoard 采用。
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self fcEnsureSnowBoardEnabled];
}

// 滑块改动后由 PSSliderCell 自动写 CustomCornerRadius；这里补写两个开关，
// 保证"我调了就生效"，不依赖用户先去 SnowBoard 面板开开关。
- (void)fcEnsureSnowBoardEnabled {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:[NSNumber numberWithBool:YES] forKey:SB_KEY_EN];
    [d setObject:[NSNumber numberWithBool:YES] forKey:SB_KEY_F];
    // 若 plist 里已有 CustomCornerRadius 则保留，不覆盖用户当前值
    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist"];
    if (!existing) {
        existing = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/jb/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist"];
    }
    id r = [existing objectForKey:SB_KEY_R];
    if (r) [d setObject:r forKey:SB_KEY_R];

    // 写偏好域（cfprefsd），并落盘真实 plist（清缓存兜底）
    for (NSString *k in d) {
        CFPreferencesSetAppValue((__bridge CFStringRef)k,
                                 (__bridge CFPropertyListRef)[d objectForKey:k],
                                 (__bridge CFStringRef)SB_DOMAIN);
    }
    CFPreferencesAppSynchronize((__bridge CFStringRef)SB_DOMAIN);

    NSArray *paths = @[
        @"/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist"
    ];
    NSMutableDictionary *merged = [NSMutableDictionary dictionaryWithDictionary:(existing ?: @{})];
    [merged addEntriesFromDictionary:d];
    for (NSString *p in paths) {
        if ([[NSFileManager defaultManager] isWritableFileAtPath:[p stringByDeletingLastPathComponent]] ||
            [[NSFileManager defaultManager] fileExistsAtPath:p]) {
            [merged writeToFile:p atomically:YES];
        }
    }

    // 通知 SnowBoard 重新加载偏好
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.snowboardprefs/reload"),
                                         NULL, NULL, YES);
}

@end
