// DesktopCustom 2.1.1 —— 完全自包含的桌面图标大小 / 圆角 / 文件夹动画圆角跟随 tweak
//
// 【2.1.1 关键修复】
//  1) 2.0 定义了自己的 %ctor 却没有调用 %init; —— Logos hook 根本没有安装，
//     所以设置页写得进偏好，但 SpringBoard 侧一个 hook 都不生效（桌面零变化）。
//  2) iOS 15 真正决定图标图片尺寸/圆角的不是单一的 iconImageInfo，而是
//     SBIconListGridLayoutConfiguration 的 -iconImageInfoForGridSizeClass: / -setIconImageInfo:forGridSizeClass:
//     （底层 ivar _iconGridSizeClassIconImageInfos 里按 size class 存了 6 组 SBIconImageInfo）。
//  3) SBHIconImageCache 自己持有 iconImageInfo 并缓存生成的图片，只改配置不 purge 缓存也不会变。
//  4) SBIconImageView 自己持有 _iconImageInfo；必须同时 hook 它的 setter/getter，并在改值时清缓存重绘。
//
// 【铁律：零外部依赖】不依赖任何第三方插件/引擎；不写别家 plist、不发别家通知。
// 全部功能由本 dylib 自己 hook SpringBoard 原生方法实现。
//
// 【安全】所有 hook 都是 Objective-C 方法级（MSHookMessageEx），不改任何 __TEXT 机器码 /
// PAC / chained fixups / 签名。每个写入路径有开关保护，关闭时返回 SpringBoard 原生值。
//
// 【耗电】纯事件驱动：仅 ctor 与 settings.changed 通知时读偏好；无 NSTimer / CFRunLoopTimer /
// dispatch_source 轮询。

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
- (void)layoutIconListsWithAnimationType:(NSInteger)type forceRelayout:(BOOL)force;
- (void)setNeedsRelayout:(BOOL)need;
- (id)iconImageCache;
- (id)folderIconImageCache;
- (id)rootIconListAtIndex:(long long)index;
- (id)dockListView;
- (id)floatingDockListView;
- (void)setIconsNeedLayout;
- (void)layoutIconsNow;
- (void)setNeedsLayout;
- (SBIconImageInfo)iconImageInfo;
- (void)setIconImageInfo:(SBIconImageInfo)info;
- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls;
- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls;
- (id)initWithName:(id)name iconImageInfo:(SBIconImageInfo)info;
- (void)purgeAllCachedImages;
- (void)clearCachedImages;
- (void)clearIconImageInfo;
- (void)updateImageAnimated:(BOOL)animated;
- (double)continuousCornerRadius;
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
    dcLog("DesktopCustom 2.1.1 prefs reloaded");
}

static BOOL dcWantChange(void) {
    return dcEnabled && (dcSizeOn || dcCornerOn);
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

// 按用户设定缩放：size 与 continuousCornerRadius 一起缩放，scale 像素比不变。
static SBIconImageInfo dcConfiguredInfo(SBIconImageInfo native) {
    SBIconImageInfo info = native;
    if (!dcInfoValid(native)) return native;
    if (dcEnabled && dcSizeOn) {
        info.size = CGSizeMake(native.size.width * dcScale, native.size.height * dcScale);
    }
    if (dcEnabled && dcCornerOn) {
        CGFloat ratio = dcCorner / 13.3;
        info.continuousCornerRadius = native.continuousCornerRadius * ratio;
        if (dcEnabled && dcSizeOn) info.continuousCornerRadius *= dcScale;
    }
    return info;
}

// ---- 原生值记忆：associated object（不用自定义 ivar，规避设置页空白坑）----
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

// ---- iOS 15 真正的源头：按 size class 的 iconImageInfo ----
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
    return dcWantChange() ? dcConfiguredInfo(native) : native;
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcNativeInfoKey, &native) || !dcInfoClose(info, dcConfiguredInfo(native))) {
        if (dcInfoValid(info)) {
            native = info;
            dcStoreNative(self, &dcNativeInfoKey, native);
        }
    }
    %orig(dcWantChange() ? dcConfiguredInfo(native) : native);
}

- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native = dcNativeForClass(self, cls, orig);
    // 防御：如果 Apple 只写通用 setter，我们写回的配置值可能被当成这里的“原生值”，
    // 此时回退到已经记录的通用原生值，避免二次缩放。
    SBIconImageInfo generic;
    if (dcLoadNative(self, &dcNativeInfoKey, &generic) && dcInfoClose(native, dcConfiguredInfo(generic))) {
        native = generic;
    }
    if (!dcInfoValid(native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcSetNativeForClass(self, cls, native);
    }
    return dcWantChange() ? dcConfiguredInfo(native) : native;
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
    SBIconImageInfo use = dcWantChange() ? dcConfiguredInfo(native) : native;
    %orig(use, cls);
}

%end

// ---- 图片缓存自己持有 iconImageInfo，必须一起改 + purge ----
%hook SBHIconImageCache

- (id)initWithName:(id)name iconImageInfo:(SBIconImageInfo)info {
    if (!dcInfoValid(info)) return %orig;
    id inst = %orig(name, dcWantChange() ? dcConfiguredInfo(info) : info);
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
    return dcWantChange() ? dcConfiguredInfo(native) : native;
}

%end

// ---- 图标视图自己持有 _iconImageInfo：setter/getter 都要改 ----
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
    return dcWantChange() ? dcConfiguredInfo(native) : native;
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcViewNativeKey, &native) || !dcInfoClose(info, dcConfiguredInfo(native))) {
        if (dcInfoValid(info)) {
            native = info;
            dcStoreNative(self, &dcViewNativeKey, native);
        }
    }
    %orig(dcWantChange() ? dcConfiguredInfo(native) : native);
}

- (double)continuousCornerRadius {
    double orig = %orig;
    if (!dcEnabled || !dcCornerOn) return orig;
    SBIconImageInfo native;
    if (dcLoadNative(self, &dcViewNativeKey, &native) && dcInfoValid(native)) {
        return dcConfiguredInfo(native).continuousCornerRadius;
    }
    return orig * (dcCorner / 13.3);
}

%end

// ---- 文件夹背景圆角：continuous 曲线 + 按 bounds 实时算 ----
static void dcApplyFolderCorner(id obj) {
    if (!dcEnabled || obj == nil) return;
    if (![obj respondsToSelector:@selector(bounds)] || ![obj respondsToSelector:@selector(layer)]) return;
    UIView *v = (UIView *)obj;
    CALayer *layer = v.layer;
    if (!layer) return;
    CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
    if (side <= 0) return;
    CGFloat ratio = dcCornerOn ? (dcCorner / 13.3) : 1.0;
    CGFloat rad = side * 0.22 * ratio;
    if (rad < 1) rad = 1;
    if (rad > side / 2.0) rad = side / 2.0;
    if ([layer respondsToSelector:@selector(setCornerCurve:)]) {
        layer.cornerCurve = kCACornerCurveContinuous;
    }
    layer.cornerRadius = rad;
}

%hook SBFloatyFolderView

- (id)initWithConfiguration:(id)configuration {
    id inst = %orig;
    if (inst && dcFolderViews) [dcFolderViews addObject:inst];
    return inst;
}

- (double)cornerRadius {
    double orig = %orig;
    if (!dcEnabled || ![(id)self respondsToSelector:@selector(bounds)]) return orig;
    CGRect b = [(id)self bounds];
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return orig;
    CGFloat ratio = dcCornerOn ? (dcCorner / 13.3) : 1.0;
    double rad = side * 0.22 * ratio;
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

%hook SBFolderIconImageView

- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    if (!dcEnabled || !dcFolderFollow) return;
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

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// ---- 设置变更后：清缓存 + 重新布局 + 重绘，纯事件驱动 ----
static void dcRefreshIcons(void) {
    @autoreleasepool {
        id icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        if (!mgr) return;

        if ([mgr respondsToSelector:@selector(iconImageCache)]) {
            id cache = [mgr iconImageCache];
            if ([cache respondsToSelector:@selector(purgeAllCachedImages)]) [cache purgeAllCachedImages];
        }

        void (^layoutList)(id) = ^(id list) {
            if (!list) return;
            if ([list respondsToSelector:@selector(setIconsNeedLayout)]) [list setIconsNeedLayout];
            if ([list respondsToSelector:@selector(layoutIconsNow)]) [list layoutIconsNow];
            if ([list respondsToSelector:@selector(setNeedsLayout)]) [list setNeedsLayout];
        };
        if ([mgr respondsToSelector:@selector(rootIconListAtIndex:)]) {
            for (long long i = 0; i < 20; i++) {
                id list = [mgr rootIconListAtIndex:i];
                if (!list) break;
                layoutList(list);
            }
        }
        if ([mgr respondsToSelector:@selector(dockListView)]) layoutList([mgr dockListView]);
        if ([mgr respondsToSelector:@selector(floatingDockListView)]) layoutList([mgr floatingDockListView]);

        if ([mgr respondsToSelector:@selector(setNeedsRelayout:)]) [mgr setNeedsRelayout:YES];
        if ([mgr respondsToSelector:@selector(layoutIconListsWithAnimationType:forceRelayout:)]) {
            [mgr layoutIconListsWithAnimationType:0 forceRelayout:YES];
        }

        if (dcImageViews) {
            for (id iv in dcImageViews) {
                if ([iv respondsToSelector:@selector(clearCachedImages)]) [iv clearCachedImages];
                if ([iv respondsToSelector:@selector(clearIconImageInfo)]) [iv clearIconImageInfo];
                if ([iv respondsToSelector:@selector(updateImageAnimated:)]) [iv updateImageAnimated:NO];
            }
        }
        if (dcFolderViews) {
            for (id fv in dcFolderViews) {
                dcApplyFolderCorner(fv);
                if ([fv respondsToSelector:@selector(setNeedsLayout)]) [fv setNeedsLayout];
            }
        }
        dcLog("DesktopCustom 2.1.1 refresh applied");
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
        // 2.0 致命 bug：自定义 %ctor 但漏了 %init，所有 hook 都没装上。2.1 必须显式 %init。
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
        dcLog("DesktopCustom 2.1.1 ctor (hooks installed, iOS15 size-class + cache fix)");
    }
}
