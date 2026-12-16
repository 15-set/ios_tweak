// DesktopCustom 2.6.0 —— 自包含的桌面图标大小 / 桌面图标圆角 / 文件夹外框与动画圆角 tweak
//
// 【2.6.0 关键修复 —— 针对真机 2.2.0 反馈】
//  1) 2.2.0「改大小只有文件夹里的图标变」根因：2.2.0 只改了 iconImageInfo 结构体，
//     却没把新的 imageInfo 应用到主屏幕的 SBIconView 上。SBIconView 需要
//     -setIconImageInfo: 与 -_updateAfterManualIconImageInfoChangeInvalidatingLayout:
//     才会真正改变桌面图标的占位尺寸。2.6.0 在 refresh 里对 rootFolderController 的
//     每个 listView 里的 SBApplicationIcon 视图做这两步（对齐已真机验证的成熟实现）。
//  2) 2.2.0「圆角」反馈：设置项改名「启用图标圆角」；功能 = 桌面图标本身（continuousCornerRadius
//     写进 iconImageInfo）+ 文件夹外框背景（layer.cornerRadius continuous）同时变圆角。
//  3) 主屏幕/dock 配置按对象 identity 识别（listLayoutProvider / layoutForIconLocation:），
//     只缩放 root + dock，不动文件夹/App资源库配置。
//  4) 写入重入保护：自己写回的缩放值不被当成新的 native，杜绝二次缩放。
//
// 【安全】全部 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名。
// 【耗电】纯事件驱动：仅 ctor 与 settings.changed 通知时读偏好；无 NSTimer/CFRunLoopTimer/dispatch_source。
// 【零外部依赖】不依赖任何第三方插件/引擎。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <math.h>
#include <string.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

typedef struct {
    CGSize size;
    CGFloat scale;
    CGFloat continuousCornerRadius;
} SBIconImageInfo;

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"
#define DC_LOG      @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC_LOG_JB   @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"

@interface NSObject (DCExt)
+ (id)sharedInstance;
- (id)iconManager;
- (id)iconImageCache;
- (id)dockListView;
- (id)listLayoutProvider;
- (id)layoutForIconLocation:(id)location;
- (id)layoutConfiguration;
- (id)rootFolderController;
- (NSUInteger)iconListViewCount;
- (id)iconListViewAtIndex:(NSUInteger)index;
- (NSArray *)subviews;
- (id)icon;
- (SBIconImageInfo)iconImageInfo;
- (void)setIconImageInfo:(SBIconImageInfo)info;
- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls;
- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls;
- (void)clearCachedImages;
- (void)clearIconImageInfo;
- (void)updateImageAnimated:(BOOL)animated;
- (void)purgeAllCachedImages;
- (void)_updateAfterManualIconImageInfoChangeInvalidatingLayout:(BOOL)invalidate;
- (id)initWithFrame:(CGRect)frame;
- (id)initWithConfiguration:(id)configuration;
- (CGRect)bounds;
- (double)cornerRadius;
- (void)setCornerRadius:(double)radius;
- (id)backgroundView;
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
    dcLog("DesktopCustom 2.6.0 prefs reloaded");
}

static BOOL dcWantChange(void) { return dcEnabled && (dcSizeOn || dcCornerOn); }

static BOOL dcInfoValid(SBIconImageInfo info) {
    return info.size.width > 0 && info.size.height > 0 && info.scale > 0;
}

// 按当前偏好把原生 info 变成目标值：
//  size：dcSizeOn 时按 dcScale 等比；corner：dcCornerOn 时按 dcCorner/13.3 等比。
//  两者独立；关闭对应开关时该维度交还原生。
static SBIconImageInfo dcConfigured(SBIconImageInfo native) {
    SBIconImageInfo info = native;
    if (!dcInfoValid(native)) return native;
    if (dcEnabled && dcSizeOn) {
        info.size = CGSizeMake(native.size.width * dcScale, native.size.height * dcScale);
    }
    if (dcEnabled && dcCornerOn) {
        info.continuousCornerRadius = native.continuousCornerRadius * (dcCorner / 13.3);
        // 尺寸放大时圆角半径同步等比，保持 squircle 观感
        if (dcEnabled && dcSizeOn) info.continuousCornerRadius *= dcScale;
    }
    return info;
}

// ---- native 记忆 + 写入重入保护 ----
static char dcNativeInfoKey;
static char dcNativeClassKey;
static BOOL dcWritingInfo = NO;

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

// ---- root 配置 identity 识别：只动主屏幕，不动文件夹/资源库 ----
static __weak id dcRootCfg = nil;
static NSHashTable *dcRootCfgSetRef = nil;
static NSHashTable *dcOtherCfgSetRef = nil;

static NSHashTable *dcRootCfgSet(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dcRootCfgSetRef = [NSHashTable weakObjectsHashTable]; });
    return dcRootCfgSetRef;
}
static NSHashTable *dcOtherCfgSet(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dcOtherCfgSetRef = [NSHashTable weakObjectsHashTable]; });
    return dcOtherCfgSetRef;
}
static void dcRegisterRoot(id cfg) {
    if (!cfg) return;
    [dcOtherCfgSet() removeObject:cfg];
    [dcRootCfgSet() addObject:cfg];
    dcRootCfg = cfg;
}

// 【黑屏修复 2.6.0】本函数只允许在「SpringBoard 启动完成后」或「用户改设置」时调用，
// 绝不在 %ctor / iconImageInfo getter 内调用（否则触发递归访问私有单例导致黑屏）。
static BOOL dcResolvingRoot = NO;
static id dcRootConfigFromProvider(void) {
    if (dcResolvingRoot) return nil;         // 重入保护：杜绝递归
    dcResolvingRoot = YES;
    id cfg = nil;
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        id provider = nil;
        if (mgr && [mgr respondsToSelector:@selector(listLayoutProvider)]) provider = [mgr listLayoutProvider];
        if (!provider && ctrl && [ctrl respondsToSelector:@selector(listLayoutProvider)]) provider = [ctrl listLayoutProvider];
        if (provider && [provider respondsToSelector:@selector(layoutForIconLocation:)]) {
            id layout = [provider layoutForIconLocation:@"SBIconLocationRoot"];
            if (layout && [layout respondsToSelector:@selector(layoutConfiguration)])
                cfg = [layout layoutConfiguration];
        }
        if (cfg) dcRegisterRoot(cfg);
    } @catch (NSException *e) {
        dcLog("DesktopCustom 2.6.0 root config resolve exception");
        cfg = nil;
    }
    dcResolvingRoot = NO;
    return cfg;
}

// 【黑屏修复】纯被动查询：只在已注册集合里判断，绝不主动访问任何 SpringBoard 单例。
// getter 被 SpringBoard 高频调用，这里必须零副作用、零递归。
static BOOL dcIsRootConfig(id cfg) {
    if (!cfg) return NO;
    return (dcRootCfg == cfg || [dcRootCfgSet() containsObject:cfg]);
}

// ---- iconImageInfo 源头 hook（只缩放主屏幕 root 配置；folder/资源库不碰）----
%hook SBIconListGridLayoutConfiguration

- (id)copyWithZone:(NSZone *)zone {
    id copy = %orig;
    if (copy) {
        if ([dcRootCfgSet() containsObject:self]) dcRegisterRoot(copy);
        SBIconImageInfo n;
        if (dcLoadNative(self, &dcNativeInfoKey, &n)) dcStoreNative(copy, &dcNativeInfoKey, n);
        NSDictionary *d = objc_getAssociatedObject(self, &dcNativeClassKey);
        if (d) objc_setAssociatedObject(copy, &dcNativeClassKey, [d mutableCopy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return copy;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    if (!dcIsRootConfig(self)) return orig;
    SBIconImageInfo native;
    BOOL known = dcLoadNative(self, &dcNativeInfoKey, &native);
    if (!dcWantChange()) return known ? native : orig;
    if (!known) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcNativeInfoKey, native);
    }
    return dcConfigured(native);
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    if (!dcWritingInfo && objc_getAssociatedObject(self, &dcNativeInfoKey))
        dcStoreNative(self, &dcNativeInfoKey, info);   // SpringBoard 写入的新值 = 新 native
    %orig;
}

- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls {
    SBIconImageInfo orig = %orig;
    if (!dcIsRootConfig(self)) return orig;
    SBIconImageInfo native = dcNativeForClass(self, cls, orig);
    if (!dcInfoValid(native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcSetNativeForClass(self, cls, native);
    }
    if (!dcWantChange()) return native;
    return dcConfigured(native);
}

- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls {
    if (!dcWritingInfo) dcSetNativeForClass(self, cls, info);
    %orig;
}

%end

// ---- 图标缓存同步（保留真机验证的 selector 实证；size 变化需清缓存）----
%hook SBHIconImageCache

- (id)initWithName:(id)name iconImageInfo:(SBIconImageInfo)info {
    if (!dcInfoValid(info)) return %orig;
    id inst = %orig(name, info);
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
    return native;
}

%end

// ---- 图标视图：保留 push 图片刷新（真机验证过的 selector）----
static NSHashTable *dcImageViews = nil;
static NSHashTable *dcFolderViews = nil;

%hook SBIconImageView

- (id)initWithFrame:(CGRect)frame {
    id inst = %orig;
    if (inst && dcImageViews) [dcImageViews addObject:inst];
    return inst;
}

- (void)clearCachedImages {
    %orig;
}

%end

// ---- 把新 imageInfo 应用到主屏幕 SBIconView（真正改变桌面图标大小/圆角）----
static void dcApplyHomeIcons(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        id rootCfg = dcRootConfigFromProvider();
        if (!mgr || !rootCfg || ![rootCfg respondsToSelector:@selector(iconImageInfo)]) return;
        SBIconImageInfo info = [rootCfg iconImageInfo];   // getter hook 已返回目标值
        if (!dcInfoValid(info)) return;

        // 【2.6.0 关键修复】SpringBoard 布局时直接读 config 内部状态，绕过 getter hook。
        // 必须把缩放后的 info 用写保护写回 config，桌面图标才会真正改变尺寸/圆角。
        // dcWritingInfo=YES 让 setIconImageInfo: hook 不把缩放值误存为新的 native 基准。
        if ([rootCfg respondsToSelector:@selector(setIconImageInfo:)]) {
            dcWritingInfo = YES;
            [rootCfg setIconImageInfo:info];
            dcWritingInfo = NO;
        }
        // grid size class 也写回（iOS15 主屏幕按 size class 取 info）
        for (NSUInteger cls = 0; cls < 4; cls++) {
            @try {
                SBIconImageInfo cinfo = [rootCfg respondsToSelector:@selector(iconImageInfoForGridSizeClass:)]
                    ? [rootCfg iconImageInfoForGridSizeClass:cls] : info;
                if (dcInfoValid(cinfo) &&
                    [rootCfg respondsToSelector:@selector(setIconImageInfo:forGridSizeClass:)]) {
                    dcWritingInfo = YES;
                    [rootCfg setIconImageInfo:cinfo forGridSizeClass:cls];
                    dcWritingInfo = NO;
                }
            } @catch (NSException *e) {}
        }

        Class appIconCls = objc_getClass("SBApplicationIcon");
        Class iconViewCls = objc_getClass("SBIconView");
        if (!appIconCls || !iconViewCls) return;

        id rootFolder = [mgr respondsToSelector:@selector(rootFolderController)] ? [mgr rootFolderController] : nil;
        if (!rootFolder || ![rootFolder respondsToSelector:@selector(iconListViewCount)] ||
            ![rootFolder respondsToSelector:@selector(iconListViewAtIndex:)]) {
            dcLog("DesktopCustom 2.6.0 apply: no rootFolderController");
            return;
        }
        NSUInteger count = MIN([rootFolder iconListViewCount], 64);
        NSUInteger applied = 0;
        for (NSUInteger i = 0; i < count; i++) {
            id listView = [rootFolder iconListViewAtIndex:i];
            if (!listView || ![listView respondsToSelector:@selector(subviews)]) continue;
            for (id v in [listView subviews]) {
                if (![v isKindOfClass:iconViewCls]) continue;
                id icon = [v respondsToSelector:@selector(icon)] ? [v icon] : nil;
                if (!icon || ![icon isKindOfClass:appIconCls]) continue;
                @try {
                    if ([v respondsToSelector:@selector(setIconImageInfo:)]) [v setIconImageInfo:info];
                    if ([v respondsToSelector:@selector(_updateAfterManualIconImageInfoChangeInvalidatingLayout:)])
                        [v _updateAfterManualIconImageInfoChangeInvalidatingLayout:YES];
                    applied++;
                } @catch (NSException *e) {}
            }
        }
        // Dock 配置写回：通过 layoutForIconLocation:@"SBIconLocationDock" 取 dock config
        id provider = nil;
        if ([mgr respondsToSelector:@selector(listLayoutProvider)]) provider = [mgr listLayoutProvider];
        if (provider && [provider respondsToSelector:@selector(layoutForIconLocation:)]) {
            @try {
                id dlayout = [provider layoutForIconLocation:@"SBIconLocationDock"];
                id dcfg = (dlayout && [dlayout respondsToSelector:@selector(layoutConfiguration)])
                    ? [dlayout layoutConfiguration] : nil;
                if (dcfg && [dcfg respondsToSelector:@selector(iconImageInfo)]) {
                    SBIconImageInfo dinfo = [dcfg iconImageInfo];
                    if (dcInfoValid(dinfo) && [dcfg respondsToSelector:@selector(setIconImageInfo:)]) {
                        dcWritingInfo = YES;
                        [dcfg setIconImageInfo:dinfo];
                        dcWritingInfo = NO;
                    }
                }
            } @catch (NSException *e) {}
        }
        // Dock 图标同步
        id dock = [mgr respondsToSelector:@selector(dockListView)] ? [mgr dockListView] : nil;
        if (dock && [dock respondsToSelector:@selector(subviews)]) {
            for (id v in [dock subviews]) {
                if (![v isKindOfClass:iconViewCls]) continue;
                id icon = [v respondsToSelector:@selector(icon)] ? [v icon] : nil;
                if (!icon || ![icon isKindOfClass:appIconCls]) continue;
                @try {
                    if ([v respondsToSelector:@selector(setIconImageInfo:)]) [v setIconImageInfo:info];
                    if ([v respondsToSelector:@selector(_updateAfterManualIconImageInfoChangeInvalidatingLayout:)])
                        [v _updateAfterManualIconImageInfoChangeInvalidatingLayout:YES];
                } @catch (NSException *e) {}
            }
        }
        char buf[160];
        snprintf(buf, sizeof(buf), "DesktopCustom 2.6.0 apply applied=%lu", (unsigned long)applied);
        dcLog(buf);
    } @catch (NSException *e) {
        dcLog("DesktopCustom 2.6.0 apply exception");
    }
}

static void dcPurgeCaches(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        if (mgr && [mgr respondsToSelector:@selector(iconImageCache)]) {
            id cache = [mgr iconImageCache];
            if (cache && [cache respondsToSelector:@selector(purgeAllCachedImages)])
                [cache purgeAllCachedImages];
        }
        if (dcImageViews) {
            for (id iv in dcImageViews) {
                @try {
                    if ([iv respondsToSelector:@selector(clearCachedImages)]) [iv clearCachedImages];
                    if ([iv respondsToSelector:@selector(clearIconImageInfo)]) [iv clearIconImageInfo];
                    if ([iv respondsToSelector:@selector(updateImageAnimated:)]) [iv updateImageAnimated:NO];
                } @catch (NSException *e) {}
            }
        }
    } @catch (NSException *e) {}
}

// ---- 文件夹【外框】圆角：continuous 曲线 + 按 bounds 实时算 ----
static void dcApplyFolderCorner(id obj) {
    if (!dcEnabled || !dcCornerOn || obj == nil) return;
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
        if ([layer respondsToSelector:@selector(setCornerCurve:)])
            layer.cornerCurve = kCACornerCurveContinuous;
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
- (void)setCornerRadius:(double)radius { %orig; dcApplyFolderCorner(self); }
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// 开合动画逐帧跟随圆角
%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    if (!dcEnabled || !dcCornerOn || !dcFolderFollow) return;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) dcApplyFolderCorner(bg);
    dcApplyFolderCorner(self);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    if (dcEnabled && dcCornerOn && dcFolderFollow) dcApplyFolderCorner(view);
}
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

%hook SBFolderIconView
- (void)layoutSubviews { %orig; dcApplyFolderCorner(self); }
%end

// ====================================================================
// 【2.6.0 真机 hook 点】开合动画时"底层原生方形动画"的根治
// 反汇编真机 SnowBoard（已验证文件夹圆角动画）确认，动画过渡走这两条路径：
//   SBIconImageCrossfadeView : _updateCornerMask / prepareGeometry
//   SBFolderIconZoomAnimator : _performAnimationToFraction:withCentralAnimationSettings:
//                              delay:alreadyAnimating:sharedCompletion:
// 当前实现只 hook 了 SBFolderIconImageView/setFloatyFolderCrossfadeFraction:，
// 不是底层方形来源，所以一直看到原生方形。2.6.0 补齐真机 hook 点。
// 真机 _updateCornerMask 内部检查 SBIconImageView（app 图标）后跳过它，
// 只给背景/裁剪层套圆角 —— 这里照做：跳过 app 图标层，其余层套 continuous 圆角。
// 全程 layer cornerCurve（GPU 渲染），不烘焙图片，无卡顿/无圆方跳变。
// ====================================================================
static BOOL dcCrossfadeLogged = NO;

static void dcApplyCrossfadeCornerTree(UIView *root) {
    if (!root || ![root isKindOfClass:[UIView class]]) return;
    @try {
        // 广度遍历，有限深度，给背景/裁剪/容器层套 continuous 圆角；
        // 跳过 app 图标本身（SBIconImageView），避免把图标切圆角（2.1.1 老毛病）。
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 256;
        while (queue.count && budget-- > 0) {
            UIView *v = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v);
            BOOL isAppIcon = (cn && strstr(cn, "SBIconImageView") != NULL);
            if (!isAppIcon) dcApplyFolderCorner(v);
            NSArray *subs = [v subviews];
            for (UIView *s in subs) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

%hook SBIconImageCrossfadeView
// crossfade 过渡视图：动画中系统会调用它更新圆角遮罩，orig 后用 continuous 圆角覆盖底层方形
- (void)_updateCornerMask {
    %orig;
    if (!dcEnabled || !dcCornerOn || !dcFolderFollow) return;
    if (!dcCrossfadeLogged) { dcCrossfadeLogged = YES; dcLog("DesktopCustom 2.6.0 crossfade corner hook active"); }
    dcApplyCrossfadeCornerTree((UIView *)self);
}
- (void)prepareGeometry {
    %orig;
    if (!dcEnabled || !dcCornerOn || !dcFolderFollow) return;
    dcApplyCrossfadeCornerTree((UIView *)self);
}
// 动画每帧布局都会触发 layoutSubviews：逐帧按当前 bounds 重算圆角，连续跟随、无跳变。
- (void)layoutSubviews {
    %orig;
    if (!dcEnabled || !dcCornerOn || !dcFolderFollow) return;
    dcApplyCrossfadeCornerTree((UIView *)self);
}
%end

// ---- 设置变更后：安全刷新 ----
static void dcRefreshIcons(void) {
    @autoreleasepool {
        dcPurgeCaches();
        dcApplyHomeIcons();
        if (dcFolderViews) {
            for (id fv in dcFolderViews) {
                @try {
                    dcApplyFolderCorner(fv);
                    if ([fv respondsToSelector:@selector(setNeedsLayout)]) [fv setNeedsLayout];
                } @catch (NSException *e) {}
            }
        }
        dcLog("DesktopCustom 2.6.0 refresh applied");
    }
}

// 【黑屏修复 2.6.0】等 SpringBoard 完全启动后再注册 root config 并刷新。
// 用 dispatch_once 保证通知与延迟兜底只执行一次；回调里才首次触碰私有单例。
static void dcOnSpringBoardReady(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            dcRootConfigFromProvider();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ dcRefreshIcons(); });
            dcLog("DesktopCustom 2.6.0 springboard ready (deferred, no ctor private access)");
        }
    });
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
        // 【黑屏修复】ctor 内绝不触碰 SBIconController 等私有单例（启动早期未就绪会崩）。
        // 只用单次延迟兜底：3 秒后 SpringBoard 已完成启动，由 dcOnSpringBoardReady 处理。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcOnSpringBoardReady(); });
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)dcOnSettingsChanged,
            (CFStringRef)DC_NOTIFY,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        dcLog("DesktopCustom 2.6.0 ctor (deferred root setup; no startup private access)");
    }
}
