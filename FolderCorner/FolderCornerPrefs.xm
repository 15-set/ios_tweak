// FolderCornerPrefs —— 桌面图标/文件夹圆角控制面板
//
// 圆角机制（实证）：SnowBoard 把圆角画进图片像素
//   (createRoundedCornerPath + UIGraphicsBeginImageContext -> 生成圆角图再 set)，
//   圆角不在 layer.cornerRadius 上。本面板滑块直接写 SnowBoard 画圆角读的真相源：
//     com.spark.snowboardprefs / CustomCornerRadius  (0-60, 默认27)
//   并打开 CustomCornerRadiusEnabled / ForceCustomCornerRadius 两个开关 + 发 reload 通知。
// 不注入 SpringBoard、不 hook 私有函数 -> 零 PAC/黑屏风险。
//
// 空白修复（1.0.3）：继承链必须按真机声明（PSViewController:UIViewController ->
//   PSListController:PSViewController），且 specifiers 用 KVC 访问 _specifiers，
//   不在子类自定义 ivar。参照已真机验证可用的 InsulationPrefs 写法。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

@class PSSpecifier;

// 继承链与真机一致（血泪教训：声明成 UITableViewController/NSObject 子类会导致
// 面板加载即崩溃或点开一片空白）。
@interface PSViewController : UIViewController
@end

@interface PSListController : PSViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

@interface PSSpecifier : NSObject
@property (nonatomic, strong) NSDictionary *properties;
@end

#define SB_DOMAIN   @"com.spark.snowboardprefs"
#define SB_KEY_R    @"CustomCornerRadius"
#define SB_KEY_EN   @"CustomCornerRadiusEnabled"
#define SB_KEY_F    @"ForceCustomCornerRadius"

@interface FolderCornerRootListController : PSListController
@end

@implementation FolderCornerRootListController

// 用 KVC 访问真机私有 ivar _specifiers，不在子类自定义 ivar（后者布局与真机冲突会崩溃/空白）。
- (NSArray *)specifiers {
    NSArray *s = nil;
    @try { s = [self valueForKey:@"_specifiers"]; } @catch (NSException *e) { s = nil; }
    if (!s) {
        s = [self loadSpecifiersFromPlistName:@"Root" target:self] ?: @[];
        @try { [self setValue:s forKey:@"_specifiers"]; } @catch (NSException *e) {}
    }
    return s;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self fcEnsureSnowBoardEnabled];
}

// 面板一出现就确保 SnowBoard 的自定义圆角开关打开，否则只写弧度也不会被采用。
- (void)fcEnsureSnowBoardEnabled {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:[NSNumber numberWithBool:YES] forKey:SB_KEY_EN];
    [d setObject:[NSNumber numberWithBool:YES] forKey:SB_KEY_F];

    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist"];
    if (!existing) {
        existing = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/jb/var/mobile/Library/Preferences/com.spark.snowboardprefs.plist"];
    }
    id r = [existing objectForKey:SB_KEY_R];
    if (r) [d setObject:r forKey:SB_KEY_R];  // 保留用户当前弧度，不覆盖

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

    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spark.snowboardprefs/reload"),
                                         NULL, NULL, YES);
}

@end
