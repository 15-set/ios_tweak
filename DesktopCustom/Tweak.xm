// DesktopCustom —— 图标大小 / 圆角 / 文件夹背景动画跟随 补充 tweak
//
// 架构（吸取以往血泪教训，绝不再犯）：
//  * 图标大小 + 图标圆角 = 设备已真机验证的 SnowBoard 引擎负责。
//    独立设置面板直接写真相源 com.spark.snowboardprefs 的
//      CustomIconSizeEnabled / CustomIconSize (0.3-1.5)
//      CustomCornerRadiusEnabled / CustomCornerRadius / ForceCustomCornerRadius
//    并 post com.spark.snowboardprefs/reload。
//    => 圆角是"画进图片像素"的（SnowBoard createRoundedCornerPath），
//       不是改 layer.cornerRadius（那招无效，FolderCorner v1 就这样废过）。
//    => 文件夹开合动画由 SnowBoard 的 SBFolderIconZoomAnimator 处理，
//       圆角在动画中天生跟随，无需我们重造 animator。
//  * 本 dylib 只补一件 SnowBoard 不管的事：把"文件夹背景视图"的圆角
//    按当前 bounds 比例实时算（layoutSubviews 每帧 -> 展开/收起动画中
//    bounds 连续变化 -> 圆角连续跟随），避免背景方形突变。
//  * 全部 hook 用 respondsToSelector / objc_getClass 保护，类或方法不存在
//    就安全跳过；绝不修改任何 __TEXT 机器码 / PAC / chained fixups（零黑屏面）。
//  * 偏好：CFPreferencesCopyAppValue + 真实 plist 回退；仅 ctor 与
//    settings.changed 时读（事件驱动），无 timer/轮询（零后台耗电）。
//  * 随意摆：Griddy.dylib 字节原样随包注入 SpringBoard，不改其二进制。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"
#define DC_LOG      @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC_LOG_JB   @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"

static BOOL     dcEnabled      = YES;
static BOOL     dcFolderFollow = YES;
static CGFloat  dcCorner       = 13.0;

static void dcLog(const char *msg) {
    int fd = open([DC_LOG UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) fd = open([DC_LOG_JB UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    struct timeval tv; gettimeofday(&tv, NULL);
    char line[512];
    int n = snprintf(line, sizeof(line), "[%ld.%06ld] %s\n", (long)tv.tv_sec, (long)tv.tv_usec, msg);
    if (n > 0) (void)write(fd, line, (size_t)n);
    close(fd);
}

static id dcPref(id key, id domain, id def) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                       (__bridge CFStringRef)domain));
    if (v != nil) return v;
    NSString *rel = [NSString stringWithFormat:@"%@.plist", domain];
    NSArray *paths = @[
        [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:rel],
        [@"/var/jb/var/mobile/Library/Preferences" stringByAppendingPathComponent:rel],
        [@"/var/root/Library/Preferences" stringByAppendingPathComponent:rel]
    ];
    for (NSString *p in paths) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d && [d objectForKey:key]) return [d objectForKey:key];
    }
    return def;
}

static void dcReloadPrefs(void) {
    dcEnabled      = [dcPref(@"Enabled"      , DC_DOMAIN, @YES) boolValue];
    dcFolderFollow = [dcPref(@"FolderFollow" , DC_DOMAIN, @YES) boolValue];
    id r = dcPref(@"CornerRadius", DC_DOMAIN, @13.0);
    dcCorner = [r isKindOfClass:[NSNumber class]] ? [r doubleValue] : 13.0;
    dcLog("DesktopCustom prefs reloaded");
}

// 文件夹背景圆角：按 bounds 比例实时算，动画中 bounds 连续变化 -> 圆角连续跟随。
// 参数用 id：%hook 的私有类在 SDK 未声明为 UIView 子类，self 无法隐式转 UIView*，
// 用 id 接收再内部强转，是 Logos hook 私有类的标准写法（不改任何机器码/签名）。
static void dcApplyCorner(id obj) {
    if (!dcEnabled || !dcFolderFollow || obj == nil) return;
    if (![obj respondsToSelector:@selector(bounds)] || ![obj respondsToSelector:@selector(layer)]) return;
    UIView *v = (UIView *)obj;
    CALayer *layer = v.layer;
    if (layer == nil) return;
    CGFloat w = v.bounds.size.width;
    if (w <= 0) return;
    CGFloat ratio = dcCorner / 30.0;                 // 用户弧度 0..1
    CGFloat rad = w * (0.12 + ratio * 0.13);         // 12%..25% 边长
    if (rad < 1) rad = 1;
    layer.cornerRadius = rad;
    if ([layer respondsToSelector:@selector(setCornerCurve:)]) {
        layer.cornerCurve = kCACornerCurveContinuous; // squircle，与 iOS 图标一致
    }
    layer.masksToBounds = YES;
}

// 只用运行时确认存在的类，逐一 hook；selector 不存在则 Logos 安全跳过。
%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyCorner(self); }
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dcApplyCorner(self); }
%end

%hook SBFolderControllerBackgroundView
- (void)layoutSubviews { %orig; dcApplyCorner(self); }
%end

%hook SBFolderBackgroundView
- (void)layoutSubviews { %orig; dcApplyCorner(self); }
%end

%ctor {
    @autoreleasepool {
        dcLog("DesktopCustom tweak ctor (build 1.0.0, folder-follow only)");
        dcReloadPrefs();
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)dcReloadPrefs,
            (CFStringRef)DC_NOTIFY,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}
