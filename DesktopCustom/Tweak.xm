// DesktopCustom 2.0 —— 完全自包含的桌面图标大小 / 圆角 / 文件夹动画圆角跟随 tweak
//
// 【铁律：零外部依赖】不依赖任何第三方插件/引擎；不写别家 plist、不发别家通知。
// 全部功能由本 dylib 自己 hook SpringBoard 原生方法实现。
//
// 【真机验证的实现路径（iOS 15.x，来源开源 tweak 实现 + iOS 15.7 SpringBoardHome 头文件 + 真机引擎反汇编交叉验证）】
//  1) 图标大小 + 图标圆角：hook SBIconListGridLayoutConfiguration 的
//     -iconImageInfo / -setIconImageInfo:。SBIconImageInfo = {CGSize size; CGFloat scale;
//     CGFloat continuousCornerRadius}。圆角是 continuousCornerRadius（squircle 连续曲线），
//     由 SpringBoard 画进图标图片像素——所以改 layer.cornerRadius 无效（FolderCorner v1 的坑）。
//     用 associated object 记住原生值，只在开关打开时返回缩放后的值，关闭时原样返回。
//  2) 文件夹背景圆角 + 开合动画跟随：hook SBFloatyFolderView 的 -cornerRadius / -setCornerRadius:
//     和 SBFolderIconImageView 的 -setFloatyFolderCrossfadeFraction:（开合 crossfade 每帧进度），
//     以及文件夹背景 view 的 -layoutSubviews，全程对 layer 设 kCACornerCurveContinuous（squircle）
//     + 按当前 bounds 实时算圆角。桌面文件夹图标的圆角与展开背景的圆角用同一条 continuous 曲线，
//     因此开合 crossfade 时形状连续，不会再出现“圆↔方跳变 / 一卡一卡”。
//
// 【安全】所有 hook 都是 Objective-C 方法级（MSHookMessageEx），不改任何 __TEXT 机器码 /
// PAC / chained fixups / 签名（floatingball 6.128/6.129 黑屏的坑）。每个写入路径有开关保护，
// 关闭时 %orig 返回 SpringBoard 原生值，不残留。所有类/方法用 respondsToSelector 保护。
//
// 【耗电】纯事件驱动：仅 ctor 与 settings.changed 通知时读偏好；无 NSTimer / CFRunLoopTimer /
// dispatch_source 轮询。Prefs 面板改值即 post 通知，dylib 收到即刷新图标，零后台常驻开销。
//
// 【清缓存可用】偏好用 CFPreferencesCopyAppValue + 三个真实 plist 路径回退，cfprefsd 清缓存后仍可读。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

// SBIconImageInfo —— 与 SpringBoard 的 SBIconImageInfo.h 一致（SBTweaker 真机验证布局）
typedef struct {
    CGSize size;
    CGFloat scale;
    CGFloat continuousCornerRadius;
} SBIconImageInfo;

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"
#define DC_LOG      @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC_LOG_JB   @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"

// 前向声明 SpringBoard 私有方法（Theos SDK 无 SpringBoard 头文件）。
// 用 NSObject category 让编译器认识 selector，纯声明不改任何实现类。
@interface NSObject (DCExt)
+ (id)sharedInstance;
- (id)iconManager;
- (void)layoutIconListsWithAnimationType:(NSInteger)type forceRelayout:(BOOL)force;
@end

// ---- 偏好（事件驱动读入）----
static BOOL     dcEnabled      = YES;   // 总开关
static BOOL     dcSizeOn       = NO;    // 图标大小
static BOOL     dcCornerOn     = NO;    // 图标/文件夹圆角
static BOOL     dcFolderFollow = YES;   // 文件夹动画圆角跟随
static CGFloat  dcScale        = 1.0;   // 图标大小倍率 0.5 - 1.5
static CGFloat  dcCorner       = 13.0;  // 圆角点数 0 - 30（对标 iOS 默认 60pt 图标 ~13.3）
static BOOL     dcWritingInfo  = NO;    // 防止 setIconImageInfo: hook 把我们的缩放值记成原生值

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

static id dcPref(id key, id def) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                       (__bridge CFStringRef)DC_DOMAIN));
    if (v != nil) return v;
    NSString *rel = [DC_DOMAIN stringByAppendingString:@".plist"];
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
    dcEnabled      = [dcPref(@"Enabled",      @YES) boolValue];
    dcSizeOn       = [dcPref(@"IconSizeEnabled",  @NO) boolValue];
    dcCornerOn     = [dcPref(@"CornerEnabled",    @NO) boolValue];
    dcFolderFollow = [dcPref(@"FolderFollow", @YES) boolValue];
    id s = dcPref(@"IconSize", @1.0);
    dcScale = [s isKindOfClass:[NSNumber class]] ? [s doubleValue] : 1.0;
    if (dcScale < 0.5) dcScale = 0.5;
    if (dcScale > 1.5) dcScale = 1.5;
    id r = dcPref(@"CornerRadius", @13.0);
    dcCorner = [r isKindOfClass:[NSNumber class]] ? [r doubleValue] : 13.0;
    if (dcCorner < 0) dcCorner = 0;
    if (dcCorner > 30) dcCorner = 30;
    dcLog("DesktopCustom 2.0 prefs reloaded");
}

static BOOL dcInfoValid(SBIconImageInfo info) {
    return info.size.width > 0 && info.size.height > 0 && info.scale > 0;
}

// 按用户设定缩放：size 与 continuousCornerRadius 一起按倍率缩放，scale 像素比保持不变。
// 圆角绝对目标值 dcCorner 以 iOS 默认 60pt 图标 ~13.3pt 为基准换算成倍率，
// 这样不同 grid size class 的原生圆角都能按同一比例缩放，避免大小图标圆角不一致。
static SBIconImageInfo dcConfiguredInfo(SBIconImageInfo native) {
    SBIconImageInfo info = native;
    if (dcEnabled && dcSizeOn) {
        info.size = CGSizeMake(native.size.width * dcScale, native.size.height * dcScale);
    }
    if (dcEnabled && dcCornerOn) {
        CGFloat cornerRatio = dcCorner / 13.3;
        info.continuousCornerRadius = native.continuousCornerRadius * cornerRatio;
        if (dcEnabled && dcSizeOn) info.continuousCornerRadius *= dcScale;
    }
    return info;
}

// ---- 原生值记忆（associated object，不自定义 ivar，避免 _fcSpecifiers 空白坑）----
static char dcNativeInfoKey;
static void dcSetNative(id cfg, SBIconImageInfo info) {
    if (!dcInfoValid(info)) return;
    objc_setAssociatedObject(cfg, &dcNativeInfoKey,
        [NSValue valueWithBytes:&info objCType:@encode(SBIconImageInfo)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static BOOL dcGetNative(id cfg, SBIconImageInfo *out) {
    NSValue *v = objc_getAssociatedObject(cfg, &dcNativeInfoKey);
    if (!v) return NO;
    [v getValue:out size:sizeof(*out)];
    return YES;
}

// ---- 图标大小 + 圆角源头 hook ----
%hook SBIconListGridLayoutConfiguration

- (id)copyWithZone:(NSZone *)zone {
    id copy = %orig;
    SBIconImageInfo native;
    if (copy && dcGetNative(self, &native)) dcSetNative(copy, native);
    return copy;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native;
    BOOL known = dcGetNative(self, &native);

    // 总开关关 / 两个子开关都关 -> 返回 SpringBoard 原值（若被我们改过则回原生值）
    BOOL wantChange = dcEnabled && (dcSizeOn || dcCornerOn);
    if (!wantChange) return known ? native : orig;

    if (!known) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcSetNative(self, native);   // 记录原生值，保证关闭能精确还原
    }
    return dcConfiguredInfo(native);
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    // SpringBoard 主动设置的新值是新的原生值；我们自己的写回不算。
    if (!dcWritingInfo && objc_getAssociatedObject(self, &dcNativeInfoKey)) {
        dcSetNative(self, info);
    }
    %orig;
}
%end

// ---- 强制立即重绘图标（面板改值收到通知时调用）----
static void dcRefreshIcons(void) {
    id icCls = objc_getClass("SBIconController");
    if (!icCls) return;
    id ctrl = [(id)icCls respondsToSelector:@selector(sharedInstance)] ? [(id)icCls sharedInstance] : nil;
    if (!ctrl) return;
    id mgr = [ctrl respondsToSelector:@selector(iconManager)] ? [ctrl iconManager] : nil;
    if (!mgr) return;
    // 让 SpringBoard 重新走一次图标布局，从而触发上面的 iconImageInfo getter 用新值重绘。
    if ([mgr respondsToSelector:@selector(layoutIconListsWithAnimationType:forceRelayout:)]) {
        [mgr layoutIconListsWithAnimationType:0 forceRelayout:YES];
    }
}

// ---- 文件夹背景圆角：连续 squircle + 按 bounds 实时算（动画中 bounds 连续变化 -> 圆角连续跟随）----
// 参数用 id：私有类在 SDK 未声明为 UIView 子类，self 无法隐式转 UIView*。
static void dcApplyFolderCorner(id obj) {
    if (!dcEnabled || !dcFolderFollow || obj == nil) return;
    if (![obj respondsToSelector:@selector(bounds)] || ![obj respondsToSelector:@selector(layer)]) return;
    UIView *v = (UIView *)obj;
    CALayer *layer = v.layer;
    if (!layer) return;
    CGFloat w = v.bounds.size.width;
    CGFloat h = v.bounds.size.height;
    CGFloat side = MIN(w, h);
    if (side <= 0) return;
    // 用同一条 continuous 曲线：圆角按当前短边比例计算，动画中尺寸连续 -> 圆角连续，
    // 且 squircle 在大圆角时自然趋近圆、小圆角时是圆角矩形，不会圆/方硬切换。
    CGFloat baseRatio = dcCornerOn ? (dcCorner / 13.3) : 1.0;
    CGFloat rad = side * 0.22 * baseRatio;   // 原生文件夹背景圆角约为短边的 ~22%
    if (rad < 1) rad = 1;
    if (rad > side / 2.0) rad = side / 2.0;
    if ([layer respondsToSelector:@selector(setCornerCurve:)]) {
        layer.cornerCurve = kCACornerCurveContinuous;
    }
    layer.cornerRadius = rad;
}

// 文件夹展开后的背景 view（展开态圆角）
%hook SBFloatyFolderView
- (double)cornerRadius {
    double orig = %orig;
    if (!dcEnabled || !dcFolderFollow) return orig;
    if (![(id)self respondsToSelector:@selector(bounds)]) return orig;
    CGRect b = [(id)self bounds];
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return orig;
    CGFloat baseRatio = dcCornerOn ? (dcCorner / 13.3) : 1.0;
    double rad = side * 0.22 * baseRatio;
    return rad > 0 ? rad : orig;
}
- (void)setCornerRadius:(double)radius {
    %orig;
    dcApplyFolderCorner(self);
}
- (void)layoutSubviews {
    %orig;
    dcApplyFolderCorner(self);
}
%end

// 文件夹图标的 crossfade 进度：开合动画每帧调用，逐帧同步圆角 -> 动画跟随不跳变
%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    if (!dcEnabled || !dcFolderFollow) return;
    // crossfade 视图与其背景逐帧应用连续圆角
    UIView *bg = nil;
    if ([(id)self respondsToSelector:@selector(backgroundView)]) bg = [(id)self backgroundView];
    if (bg) dcApplyFolderCorner(bg);
    dcApplyFolderCorner(self);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    if (dcEnabled && dcFolderFollow) dcApplyFolderCorner(view);
}
- (void)layoutSubviews {
    %orig;
    dcApplyFolderCorner(self);
}
%end

// 文件夹背景裁剪视图 / 背景 view：布局时应用连续圆角
%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// ---- 设置变更回调：读新偏好 + 延迟重绘图标（事件驱动，无轮询）----
static void dcOnSettingsChanged(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @autoreleasepool {
        dcReloadPrefs();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcRefreshIcons(); });
    }
}

// ---- 构造：读偏好 + 注册设置变更通知 ----
%ctor {
    @autoreleasepool {
        dcLog("DesktopCustom 2.0 ctor (self-contained, no external tweak dependency)");
        dcReloadPrefs();
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)dcOnSettingsChanged,
            (CFStringRef)DC_NOTIFY,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}
