// DesktopCustom 2.2.0 —— 完全自包含的桌面图标大小 / 文件夹外框与动画圆角 tweak
//
// 【2.2.0 关键修复 —— 针对真机反馈】
//  1) 安全模式根因：2.1.1 的 dcRefreshIcons() 调用了签名不确定的 SpringBoard 私有方法
//     （layoutIconListsWithAnimationType:forceRelayout: / setNeedsRelayout: / setIconsNeedLayout /
//     layoutIconsNow / rootIconListAtIndex:）。真机日志出现 ctor + 两次 prefs reloaded，
//     却始终没有 refresh applied —— 说明改设置后 SpringBoard 在这些调用中崩溃重启进安全模式。
//     2.2.0 只调用签名确定的方法（清缓存 + UIView 公开 setNeedsLayout），并全程 @try/@catch。
//  2) 圆角改错地方根因：2.1.1 把圆角写进 SBIconImageInfo.continuousCornerRadius，
//     那改变的是【图标图片本身的 squircle 形状】，所以连文件夹里的小图标都变圆了。
//     2.2.0 不再改图标圆角 —— 图标只按原生 squircle（大小等比时圆角同步等比）；
//     圆角滑块只作用于【文件夹外框背景 layer】与【开合动画逐帧圆角】，正是用户要的“外面和动画”。
//
// 【铁律：零外部依赖】不依赖任何第三方插件/引擎；不写别家 plist、不发别家通知。
// 【安全】全部 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名。
// 【耗电】纯事件驱动：仅 ctor 与 settings.changed 通知时读偏好；无 NSTimer/CFRunLoopTimer/dispatch_source。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <math.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

// 与 iOS 15 SpringBoardHome 的 SBIconImageInfo.h 完全一致
typedef struct {
    CGSize size;
    CGFloat scale;
    CGFloat continuousCornerRadius;
} SBIconImageInfo;

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"
#define DC_LOG      @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC_LOG_JB   @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"

// SpringBoard 私有类/方法前向声明（Theos SDK 无这些头文件）
@interface NSObject (DCExt)
+ (id)sharedInstance;
- (id)iconManager;
- (id)iconImageCache;
- (double)cornerRadius;
- (void)setCornerRadius:(double)radius;
- (id)backgroundView;
- (SBIconImageInfo)iconImageInfo;
- (void)setIconImageInfo:(SBIconImageInfo)info;
- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls;
- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls;
- (void)clearCachedImages;
- (void)clearIconImageInfo;
- (void)updateImageAnimated:(BOOL)animated;
- (void)purgeAllCachedImages;
- (id)initWithFrame:(CGRect)frame;
- (id)initWithConfiguration:(id)configuration;
- (CGRect)bounds;
@end

// ---- 事件驱动偏好 ----
static BOOL     dcEnabled      = YES;
static BOOL     dcSizeOn       = YES;
static BOOL     dcCornerOn     = YES;
static BOOL     dcFolderFollow = YES;
static CGFloat  dcScale        = 1.0;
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
    dcEnabled      = [dcPref(@"Enabled",          @YES) boolValue];
    dcSizeOn       = [dcPref(@"IconSizeEnabled",  @YES) boolValue];
    dcCornerOn     = [dcPref(@"CornerEnabled",    @YES) boolValue];
    dcFolderFollow = [dcPref(@"FolderFollow",     @YES) boolValue];
    id s = dcPref(@"IconSize", @1.0);
    dcScale = [s isKindOfClass:[NSNumber class]] ? [s doubleValue] : 1.0;
    if (dcScale < 0.5) dcScale = 0.5;
    if (dcScale > 1.5) dcScale = 1.5;
    id r = dcPref(@"CornerRadius", @13.0);
    dcCorner = [r isKindOfClass:[NSNumber class]] ? [r doubleValue] : 13.0;
    if (dcCorner < 0) dcCorner = 0;
    if (dcCorner > 30) dcCorner = 30;
    dcLog("DesktopCustom 2.2.0 prefs reloaded");
}

static BOOL dcWantSizeChange(void) {
    return dcEnabled && dcSizeOn;
}

static BOOL dcInfoValid(SBIconImageInfo info) {
    return info.size.width > 0 && info.size.height > 0 && info.scale > 0;
}

static BOOL dcInfoClose(SBIconImageInfo a, SBIconImageInfo b) {
    return fabs(a.size.width - b.size.width) < 0.05 &&
           fabs(a.size.height - b.size.height) < 0.05 &&
           fabs(a.scale - b.scale) < 0.01 &&
           fabs(a.continuousCornerRadius - b.continuousCornerRadius) < 0.05;
}

// 只缩放图标尺寸；2.2.0 起【不再用圆角滑块改图标形状】。
// size 放大时圆角半径同步等比，仅为保持 iOS 原生 squircle 观感，与圆角滑块无关。
static SBIconImageInfo dcConfiguredInfo(SBIconImageInfo native) {
    SBIconImageInfo info = native;
    if (!dcInfoValid(native)) return native;
    if (dcWantSizeChange()) {
        info.size = CGSizeMake(native.size.width * dcScale, native.size.height * dcScale);
        info.continuousCornerRadius = native.continuousCornerRadius * dcScale;
    }
    return info;
}

// ---- 原生 size 记忆：associated object（不用自定义 ivar，规避设置页空白坑）----
static char dcNativeInfoKey;
static char dcNativeClassKey;
static char dcViewNativeKey;

static void dcStoreNative(id obj, const void *key, SBIconImageInfo info) {
    if (!obj || !dcInfoValid(info)) return;
    objc_setAssociatedObject(obj, key,
        [NSValue valueWithBytes:&info objCType:@encode(SBIconImageInfo)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static BOOL dcLoadNative(id obj, const void *key, SBIconImageInfo *out) {
    if (!obj) return NO;
    NSValue *v = objc_getAssociatedObject(obj, key);
    if (!v) return NO;
    [v getValue:out size:sizeof(*out)];
    return dcInfoValid(*out);
}
static SBIconImageInfo dcNativeForClass(id obj, NSUInteger cls, SBIconImageInfo fallback) {
    NSDictionary *d = objc_getAssociatedObject(obj, &dcNativeClassKey);
    NSValue *v = [d objectForKey:@(cls)];
    SBIconImageInfo out;
    if (v) {
        [v getValue:&out size:sizeof(out)];
        if (dcInfoValid(out)) return out;
    }
    return fallback;
}
static void dcSetNativeForClass(id obj, NSUInteger cls, SBIconImageInfo info) {
    if (!obj || !dcInfoValid(info)) return;
    NSMutableDictionary *d = objc_getAssociatedObject(obj, &dcNativeClassKey);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(obj, &dcNativeClassKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [d setObject:[NSValue valueWithBytes:&info objCType:@encode(SBIconImageInfo)] forKey:@(cls)];
}

// ---- iOS 15 图标尺寸源头：按 size class 的 iconImageInfo（只改 size）----
%hook SBIconListGridLayoutConfiguration

- (id)copyWithZone:(NSZone *)zone {
    id copy = %orig;
    if (copy) {
        SBIconImageInfo n;
        if (dcLoadNative(self, &dcNativeInfoKey, &n)) dcStoreNative(copy, &dcNativeInfoKey, n);
        NSDictionary *d = objc_getAssociatedObject(self, &dcNativeClassKey);
        if (d) objc_setAssociatedObject(copy, &dcNativeClassKey, [d mutableCopy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return copy;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcNativeInfoKey, &native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcNativeInfoKey, native);
    }
    return dcWantSizeChange() ? dcConfiguredInfo(native) : native;
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcNativeInfoKey, &native) || !dcInfoClose(info, dcConfiguredInfo(native))) {
        if (dcInfoValid(info)) {
            native = info;
            dcStoreNative(self, &dcNativeInfoKey, native);
        }
    }
    %orig(dcWantSizeChange() ? dcConfiguredInfo(native) : native);
}

- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native = dcNativeForClass(self, cls, orig);
    SBIconImageInfo generic;
    if (dcLoadNative(self, &dcNativeInfoKey, &generic) && dcInfoClose(native, dcConfiguredInfo(generic))) {
        native = generic;
    }
    if (!dcInfoValid(native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcSetNativeForClass(self, cls, native);
    }
    return dcWantSizeChange() ? dcConfiguredInfo(native) : native;
}

- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls {
    SBIconImageInfo native = dcNativeForClass(self, cls, info);
    SBIconImageInfo generic;
    if (dcLoadNative(self, &dcNativeInfoKey, &generic) && dcInfoClose(native, dcConfiguredInfo(generic))) {
        native = generic;
    }
    if (!dcInfoClose(info, dcConfiguredInfo(native)) && dcInfoValid(info)) {
        native = info;
        dcSetNativeForClass(self, cls, native);
    }
    SBIconImageInfo use = dcWantSizeChange() ? dcConfiguredInfo(native) : native;
    %orig(use, cls);
}

%end

// ---- 图片缓存自身持有 iconImageInfo，需同步 size 并 purge ----
%hook SBHIconImageCache

- (id)initWithName:(id)name iconImageInfo:(SBIconImageInfo)info {
    if (!dcInfoValid(info)) return %orig;
    id inst = %orig(name, dcWantSizeChange() ? dcConfiguredInfo(info) : info);
    if (inst) dcStoreNative(inst, &dcNativeInfoKey, info);
    return inst;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcNativeInfoKey, &native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcNativeInfoKey, native);
    }
    return dcWantSizeChange() ? dcConfiguredInfo(native) : native;
}

%end

// ---- 图标视图自身持有 _iconImageInfo（只改 size；圆角不再碰图标本身）----
static NSHashTable *dcImageViews = nil;
static NSHashTable *dcFolderViews = nil;

%hook SBIconImageView

- (id)initWithFrame:(CGRect)frame {
    id inst = %orig;
    if (inst && dcImageViews) [dcImageViews addObject:inst];
    return inst;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcViewNativeKey, &native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcViewNativeKey, native);
    }
    return dcWantSizeChange() ? dcConfiguredInfo(native) : native;
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcViewNativeKey, &native) || !dcInfoClose(info, dcConfiguredInfo(native))) {
        if (dcInfoValid(info)) {
            native = info;
            dcStoreNative(self, &dcViewNativeKey, native);
        }
    }
    %orig(dcWantSizeChange() ? dcConfiguredInfo(native) : native);
}

%end

// ---- 文件夹【外框】圆角：continuous 曲线 + 按 bounds 实时算（用户要的“外面”）----
static void dcApplyFolderCorner(id obj) {
    if (!dcEnabled || !dcCornerOn || obj == nil) return;   // 关闭时完全不干预，交还原生
    if (![obj respondsToSelector:@selector(bounds)] || ![obj respondsToSelector:@selector(layer)]) return;
    UIView *v = (UIView *)obj;
    CALayer *layer = v.layer;
    if (!layer) return;
    @try {
        CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
        if (side <= 0) return;
        CGFloat rad = side * 0.22 * (dcCorner / 13.3);
        if (rad < 1) rad = 1;
        if (rad > side / 2.0) rad = side / 2.0;
        if ([layer respondsToSelector:@selector(setCornerCurve:)]) {
            layer.cornerCurve = kCACornerCurveContinuous;
        }
        layer.masksToBounds = YES;
        layer.cornerRadius = rad;
    } @catch (NSException *e) {}
}

%hook SBFloatyFolderView

- (id)initWithConfiguration:(id)configuration {
    id inst = %orig;
    if (inst && dcFolderViews) [dcFolderViews addObject:inst];
    return inst;
}

- (double)cornerRadius {
    double orig = %orig;
    if (!dcEnabled || !dcCornerOn || ![(id)self respondsToSelector:@selector(bounds)]) return orig;
    CGRect b = [(id)self bounds];
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return orig;
    double rad = side * 0.22 * (dcCorner / 13.3);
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

// 开合动画逐帧跟随：fraction 每帧变化时按当前 bounds 重算外框圆角（用户要的“动画”）
%hook SBFolderIconImageView

- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    if (!dcEnabled || !dcCornerOn || !dcFolderFollow) return;
    UIView *bg = nil;
    if ([(id)self respondsToSelector:@selector(backgroundView)]) bg = [(id)self backgroundView];
    if (bg) dcApplyFolderCorner(bg);
    dcApplyFolderCorner(self);
}

- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    if (dcEnabled && dcCornerOn && dcFolderFollow) dcApplyFolderCorner(view);
}

- (void)layoutSubviews {
    %orig;
    dcApplyFolderCorner(self);
}

%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// FolderCorner 真机验证过的类：桌面文件夹图标外框，布局后落笔
%hook SBFolderIconView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// ---- 设置变更后：只做签名确定的安全调用；绝不调用会崩 SpringBoard 的私有方法 ----
static void dcRefreshIcons(void) {
    @autoreleasepool {
        // 2.1.1 崩溃链：这里调用了 layoutIconListsWithAnimationType:forceRelayout: /
        // setNeedsRelayout: / setIconsNeedLayout / layoutIconsNow / rootIconListAtIndex:，
        // 真机 iOS15.3.1 上签名不符导致 SpringBoard 崩溃。2.2.0 全部移除。
        if (dcImageViews) {
            for (id iv in dcImageViews) {
                @try {
                    if ([iv respondsToSelector:@selector(clearCachedImages)]) [iv clearCachedImages];
                    if ([iv respondsToSelector:@selector(clearIconImageInfo)]) [iv clearIconImageInfo];
                    if ([iv respondsToSelector:@selector(updateImageAnimated:)]) [iv updateImageAnimated:NO];
                    if ([iv respondsToSelector:@selector(setNeedsLayout)]) [iv setNeedsLayout];
                } @catch (NSException *e) {}
            }
        }
        if (dcFolderViews) {
            for (id fv in dcFolderViews) {
                @try {
                    dcApplyFolderCorner(fv);
                    if ([fv respondsToSelector:@selector(setNeedsLayout)]) [fv setNeedsLayout];
                } @catch (NSException *e) {}
            }
        }
        // 清 SpringBoard 图标缓存（无参方法，签名确定；仍加 try 保护）
        @try {
            Class ic = objc_getClass("SBIconController");
            if (ic && [ic respondsToSelector:@selector(sharedInstance)]) {
                id ctrl = [ic sharedInstance];
                id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
                if (mgr && [mgr respondsToSelector:@selector(iconImageCache)]) {
                    id cache = [mgr iconImageCache];
                    if (cache && [cache respondsToSelector:@selector(purgeAllCachedImages)])
                        [cache purgeAllCachedImages];
                }
            }
        } @catch (NSException *e) {}
        dcLog("DesktopCustom 2.2.0 refresh applied");
    }
}

static void dcOnSettingsChanged(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @autoreleasepool {
        dcReloadPrefs();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcRefreshIcons(); });
    }
}

%ctor {
    @autoreleasepool {
        %init;
        dcImageViews = [NSHashTable weakObjectsHashTable];
        dcFolderViews = [NSHashTable weakObjectsHashTable];
        dcReloadPrefs();
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)dcOnSettingsChanged,
            (CFStringRef)DC_NOTIFY,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        dcLog("DesktopCustom 2.2.0 ctor (hooks installed; icon size via Info, folder outer+animation corner)");
    }
}
