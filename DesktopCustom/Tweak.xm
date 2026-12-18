// DesktopCustom 5.0.1 —— 文件夹圆角动画增强（三合一基础版）
//
// 【5.0.0 架构重写 · 用户 2026-12-18 定稿】
//   本插件从此【只做一件事】：文件夹打开/关闭动画时，背景圆角连续跟随 SnowBoard 的圆角设置，
//   圆↔方无跳变、无"放大又缩小"抖动、无卡顿。
//
//   ★ 关键决策（用户明确要求）：桌面图标大小 / 桌面图标圆角 / widget / 角标 / 主题包
//     这些功能【全部删除】，一律交给已安装的 SnowBoard 本体负责。
//     本 dylib 不再 hook SBIconImageInfo / SBIconImageView 圆角 / 角标 / 图标大小。
//     原因：旧版 DesktopCustom 与 SnowBoard 同时逐帧改同一批图标层的圆角/尺寸，
//           两套公式互相覆盖 = 用户看到的"改了图标大小后，开合动画放大又缩小、
//           方形和圆形背景来回切换"的真正根因（跨插件冲突，不是圆角公式本身）。
//     删掉图标功能后，本 dylib 只写文件夹背景层，全局只有一个写入者，冲突消失。
//
// 【圆角动画修复（整合 SBFolderRound 增强插件 1.2.1 的逐帧重写，修正 1.2.2 的倒退）】
//   · 逐帧重写必须保留：iOS 文件夹开合是逐帧改 bounds/frame 重新布局（不是纯 transform
//     scale）。1.2.2 误删逐帧重写 → cornerRadius 停在旧值 → 方形圆形切换。5.0.0 恢复。
//   · 幂等去重：关联对象缓存 {w,h,r}，变化 <0.5pt 直接跳过，杜绝同一帧多 hook 重复写同一
//     layer、重复重建 CGPath（既防抖动又省帧预算）。
//   · 统一基准：cornerRadius 与 mask.path 都用 layer.bounds（同一套坐标），mask.path 半径
//     MIN(rad, 短边/2)，消除形状错乱。
//   · setDisableActions:YES：属性写入瞬时生效，杜绝隐式 CALayer 动画回弹 = "先缩后放"。
//   · 半径公式：短边 60→288pt 单调线性插值，分母 (288-60)=228 钳制 [0,1]，全程无阶跃/回落。
//   · 白名单只认明确的文件夹背景视觉层；最高优先级排除所有 SBIcon*/SBFolderIcon*/九宫格/
//     文字/角标/圆角裁切容器。默认 NO，杜绝误伤带 mask 的图标层。
//
// 【偏好真相源 = SnowBoard 自己的域】com.spark.snowboardprefs
//   CustomCornerRadiusEnabled（开关）+ CustomCornerRadius（滑块 0~30，默认 13）。
//   CFPreferencesCopyAppValue + 真实 plist 文件回退（清缓存/杀 cfprefsd 后仍可用）。
//   SnowBoard 设置刷新通知 com.spark.snowboard.* —— 本 tweak 只【监听】不发。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
//       零外部 tweak 依赖，不写别家 plist、不发别家通知；纯事件驱动无 timer 无轮询；
//       不自动 respring；无显式锁，weak + 有界；RootHide arm64e 自包含。
//       主题包 / 图标大小 / 图标圆角 / widget / 角标 全部由 SnowBoard 本体负责，本包不碰。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

// iOS 15 SDK 已提供 kCACornerCurveContinuous（extern 常量，非宏），直接用，勿写 #ifndef 兜底覆盖
#define DC5_DOMAIN      @"com.spark.snowboardprefs"
#define DC5_KEY_RADIUS  @"CustomCornerRadius"
#define DC5_KEY_ENABLE  @"CustomCornerRadiusEnabled"
#define DC5_KEY_FORCE   @"ForceCustomCornerRadius"
#define DC5_LOG_MAIN    @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC5_LOG_JB      @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"
#define DC5_GEOM_KEY    "dc5Geom"

// ---- 一次性日志（静态位标记，避免逐帧刷屏）----
static unsigned int dc5LoggedBits = 0;
static void dc5LogOnce(unsigned int bit, const char *msg) {
    if (dc5LoggedBits & bit) return;
    dc5LoggedBits |= bit;
    @try {
        const char *paths[] = {[DC5_LOG_MAIN fileSystemRepresentation], [DC5_LOG_JB fileSystemRepresentation]};
        for (int i = 0; i < 2; i++) {
            if (!paths[i]) continue;
            FILE *f = fopen(paths[i], "a");
            if (f) { fprintf(f, "%s\n", msg); fclose(f); }
        }
    } @catch (NSException *e) {}
}

// ---- 活跃视图（weak，避免持有已关闭文件夹导致内存滞留）----
static UIView *__weak dc5ActiveFolderView = nil;
static UIView *__weak dc5ActiveFolderIcon = nil;

// ---- 偏好（事件驱动重读，0.25s 节流；通知到达可强制重读）----
static BOOL     dc5Enabled = NO;
static CGFloat  dc5Corner  = 13.0;
static double   dc5LastReloadTime = -1000.0;
static volatile BOOL dc5ForceReload = NO;

static double dc5Now(void) {
    return (double)CFAbsoluteTimeGetCurrent();
}

// 从 SnowBoard plist 文件读（真相源，清 cfprefsd 缓存后仍可用）；找不到再回退 CFPreferences。
static id dc5PrefFromFiles(NSString *key) {
    NSString *rel = [DC5_DOMAIN stringByAppendingString:@".plist"];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *fd = [NSDictionary dictionaryWithContentsOfFile:
                            [base stringByAppendingPathComponent:rel]];
        id v = [fd objectForKey:key];
        if (v) return v;
    }
    return nil;
}

static id dc5PrefValue(NSString *key) {
    id v = dc5PrefFromFiles(key);
    if (v) return v;
    CFPropertyListRef p = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)DC5_DOMAIN);
    if (p) return CFBridgingRelease(p);
    return nil;
}

static void dc5ReloadPrefs(BOOL force) {
    double now = dc5Now();
    if (!force && !dc5ForceReload && (now - dc5LastReloadTime) < 0.25) return;
    dc5LastReloadTime = now;
    dc5ForceReload = NO;
    @try {
        id ev = dc5PrefValue(DC5_KEY_ENABLE);
        BOOL enableOn = [ev isKindOfClass:[NSNumber class]] ? [ev boolValue] : NO;
        id fv = dc5PrefValue(DC5_KEY_FORCE);
        if ([fv isKindOfClass:[NSNumber class]] && [fv boolValue]) enableOn = YES;
        dc5Enabled = enableOn;

        id rv = dc5PrefValue(DC5_KEY_RADIUS);
        CGFloat r = [rv isKindOfClass:[NSNumber class]] ? [rv doubleValue] : 13.0;
        if (r < 0) r = 0;
        if (r > 30) r = 30;
        dc5Corner = r;
        char msg[200];
        snprintf(msg, sizeof(msg), "DC5 5.0.1 PREFS enabled=%d corner=%.1f domain=%s",
                 dc5Enabled ? 1 : 0, dc5Corner, [DC5_DOMAIN UTF8String]);
        dc5LogOnce(1 << 4, msg);
    } @catch (NSException *e) {}
}

// ====================================================================
// 5.0.1 修复：改图标大小后，文件夹九宫格预览缓存同步重建。
// 九宫格预览不是 9 个独立小视图，而是 SBFolderIconImageCache 里的一张合成位图。
// SnowBoard 改 CustomIconSize 后只刷桌面图标缓存，不会换掉 SBFolderIconImageCache，
// 于是开合动画先显示旧尺寸的九宫格预览（=用户看到的"9 个图标先缩放"），
// 切到真实文件夹视图时才用新尺寸重绘（=还原）。4.7.5 有这段重置，5.0.0 重写误删。
// 这里只做【缓存重建】，绝不烘焙圆角/不改图标 size/size 交给 SnowBoard，避免跨插件冲突。
// 只在图标大小真正变化时触发一次（延迟等 SnowBoard 先应用新 size），圆角变化不触发。
// ====================================================================
static BOOL dc5PreviewResetScheduled = NO;
static double dc5LastIconSize = 1.0;

static void dc5RefreshOneIconImage(id iconView) {
    if (!iconView) return;
    @try {
        SEL sIcon = @selector(icon);
        id icon = [iconView respondsToSelector:sIcon] ? ((id (*)(id, SEL))objc_msgSend)(iconView, sIcon) : nil;
        if (icon && [icon respondsToSelector:@selector(purgeCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(icon, @selector(purgeCachedImages));
        if ([iconView respondsToSelector:@selector(clearCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(clearCachedImages));
        if ([iconView respondsToSelector:@selector(_clearCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(_clearCachedImages));
        if ([iconView respondsToSelector:@selector(reloadIconImage)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(reloadIconImage));
        if ([iconView respondsToSelector:@selector(updateImageAnimated:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(iconView, @selector(updateImageAnimated:), NO);
    } @catch (NSException *e) {}
}

static void dc5ResetFolderPreviewCache(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        if (!icCls || ![icCls respondsToSelector:@selector(sharedInstance)]) return;
        id ctrl = ((id (*)(id, SEL))objc_msgSend)((id)icCls, @selector(sharedInstance));
        if (!ctrl) return;
        SEL selRoot = NSSelectorFromString(@"_rootFolderController");
        id rootFC = [ctrl respondsToSelector:selRoot] ? ((id (*)(id, SEL))objc_msgSend)(ctrl, selRoot) : nil;
        if (!rootFC) return;

        // ① reload 图标模型（让 SnowBoard 用新 size 重新生成单图标）
        SEL selModel = @selector(iconModel);
        id model = [rootFC respondsToSelector:selModel] ? ((id (*)(id, SEL))objc_msgSend)(rootFC, selModel) : nil;
        if (model && [model respondsToSelector:@selector(reloadIcons)])
            ((void (*)(id, SEL))objc_msgSend)(model, @selector(reloadIcons));

        // ② 换掉 SBFolderIconImageCache：旧合成预览图作废 → 用新 size 重合成
        Class ficCls = objc_getClass("SBFolderIconImageCache");
        SEL selGet = NSSelectorFromString(@"folderIconImageCache");
        SEL selSet = NSSelectorFromString(@"setFolderIconImageCache:");
        if (ficCls && [rootFC respondsToSelector:selGet] && [rootFC respondsToSelector:selSet]) {
            id oldCache = ((id (*)(id, SEL))objc_msgSend)(rootFC, selGet);
            SEL selInitLayout = NSSelectorFromString(@"initWithListLayout:");
            SEL selListLayout = NSSelectorFromString(@"listLayout");
            id newCache = nil;
            if ([ficCls instancesRespondToSelector:selInitLayout] && oldCache &&
                [oldCache respondsToSelector:selListLayout]) {
                id layout = ((id (*)(id, SEL))objc_msgSend)(oldCache, selListLayout);
                if (layout) {
                    id alloced = ((id (*)(id, SEL))objc_msgSend)((id)ficCls, @selector(alloc));
                    newCache = ((id (*)(id, SEL, id))objc_msgSend)(alloced, selInitLayout, layout);
                }
            }
            if (!newCache) {
                id alloced = ((id (*)(id, SEL))objc_msgSend)((id)ficCls, @selector(alloc));
                newCache = ((id (*)(id, SEL))objc_msgSend)(alloced, @selector(init));
            }
            if (newCache) ((void (*)(id, SEL, id))objc_msgSend)(rootFC, selSet, newCache);
        }

        // ③ 刷新当前展示中的图标视图（清缓存 + 重载 image）
        SEL selEnum = NSSelectorFromString(@"enumerateDisplayedIconViewsUsingBlock:");
        if ([rootFC respondsToSelector:selEnum]) {
            void (^blk)(id) = ^(id iv) { dc5RefreshOneIconImage(iv); };
            ((void (*)(id, SEL, id))objc_msgSend)(rootFC, selEnum, blk);
        }
        dc5LogOnce(1 << 7, "DC5 5.0.1 folder preview cache reset on icon size change");
    } @catch (NSException *e) {}
}

// 读取当前生效的图标大小（开=CustomIconSize，关=1.0）
static double dc5CurrentIconSize(void) {
    @try {
        id en = dc5PrefValue(@"CustomIconSizeEnabled");
        BOOL on = [en isKindOfClass:[NSNumber class]] ? [en boolValue] : NO;
        if (!on) return 1.0;
        id sz = dc5PrefValue(@"CustomIconSize");
        return [sz isKindOfClass:[NSNumber class]] ? [sz doubleValue] : 1.0;
    } @catch (NSException *e) { return 1.0; }
}

// SnowBoard 设置刷新通知 —— 只监听，不发、不写别家 plist。
static void dc5Notify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dc5ForceReload = YES;
    dc5ReloadPrefs(YES);
    // 只在图标大小变化时重建九宫格预览缓存；圆角等其他变化不触发
    double cur = dc5CurrentIconSize();
    if (fabs(cur - dc5LastIconSize) < 0.005) return;
    dc5LastIconSize = cur;
    if (dc5PreviewResetScheduled) return;
    dc5PreviewResetScheduled = YES;
    // 延迟等 SnowBoard 先应用新 size；一次性 dispatch，非常驻 timer
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        dc5ResetFolderPreviewCache();
        dc5PreviewResetScheduled = NO;
    });
}

// ---- 连续半径：短边 60→288pt 单调线性插值，全程无阶跃、无回落 ----
static CGFloat dc5RadiusForBounds(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    CGFloat rSmall = dc5Corner;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 60.0 * 0.5) rSmall = 60.0 * 0.5;
    CGFloat rLarge = dc5Corner * 2.9;
    if (rLarge < 8) rLarge = 8;
    if (rLarge > 288.0 * 0.42) rLarge = 288.0 * 0.42;
    if (side <= 60.0) return rSmall;
    if (side >= 288.0) return rLarge;
    CGFloat t = (side - 60.0) / (288.0 - 60.0);
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    return rSmall + (rLarge - rSmall) * t;
}

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path（幂等 + 统一 bounds 基准）----
static void dc5RoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!dc5Enabled || !layer) return;
    @try {
        CGFloat w = bounds.size.width, h = bounds.size.height;
        if (w <= 0 || h <= 0) return;
        CGFloat rad = dc5RadiusForBounds(bounds);
        if (rad <= 0) return;
        // 幂等：同一帧多个 hook 重复触发时，几何未变直接跳过
        NSDictionary *g = objc_getAssociatedObject(layer, DC5_GEOM_KEY);
        if (g) {
            CGFloat pw = [g[@"w"] doubleValue];
            CGFloat ph = [g[@"h"] doubleValue];
            CGFloat pr = [g[@"r"] doubleValue];
            if (fabs(pw - w) < 0.5 && fabs(ph - h) < 0.5 && fabs(pr - rad) < 0.5) return;
        }
        [CATransaction begin];
        @try {
            [CATransaction setDisableActions:YES];
            if ([layer respondsToSelector:@selector(setCornerCurve:)])
                layer.cornerCurve = kCACornerCurveContinuous;
            layer.masksToBounds = YES;
            layer.cornerRadius = rad;
            CALayer *m = layer.mask;
            if (m && [m isKindOfClass:[CAShapeLayer class]]) {
                // mask.path 用 mask 自己的 bounds（正确坐标系），半径钳制到短边/2
                CGRect mb = m.bounds;
                if (mb.size.width > 0 && mb.size.height > 0) {
                    CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                    if (mr < 1) mr = 1;
                    ((CAShapeLayer *)m).path = [UIBezierPath bezierPathWithRoundedRect:
                                                CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                             cornerRadius:mr].CGPath;
                }
            }
        } @finally {
            [CATransaction commit];
        }
        objc_setAssociatedObject(layer, DC5_GEOM_KEY,
            @{@"w":@(w), @"h":@(h), @"r":@(rad)}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {}
}

// ---- 白名单：只改文件夹【背景视觉层】，绝不碰图标/文字/角标/九宫格容器 ----
static BOOL dc5IsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
    (void)layer;
    if (!cn) return NO;
    // 最高优先级排除：所有图标 / 九宫格 / 圆角裁切容器（先排掉，杜绝误伤）
    if (strstr(cn, "SBIcon")) return NO;
    if (strstr(cn, "SBFolderIcon")) return NO;
    if (strstr(cn, "SBFTouchPassThrough")) return NO;
    if (strstr(cn, "Legibility") || strstr(cn, "Label") || strstr(cn, "Text")) return NO;
    if (strstr(cn, "PageControl") || strstr(cn, "Badge") || strstr(cn, "GridWrapper")) return NO;
    // 明确白名单：只有这几个是文件夹背景视觉层
    if (strstr(cn, "SBFloatyFolderBackgroundClipView")) return YES;
    if (strstr(cn, "SBFolderBackgroundView")) return YES;
    if (strstr(cn, "sparkFolderBackgroundLayer")) return YES;
    if (strstr(cn, "sb_folderBackgroundLayer")) return YES;
    if (strstr(cn, "SBFloatyFolderView")) return isRoot ? NO : YES;
    if (strstr(cn, "MTMaterialView")) return YES;      // 材质背景（调用处另有安全门）
    return NO;   // 默认不动，杜绝误伤
}

// ---- 递归处理 CALayer 子树（覆盖 SnowBoard 动态添加的自定义背景 sublayer）----
static void dc5FixLayerTree(CALayer *layer, BOOL isRoot, int depth) {
    if (!layer || depth > 12) return;
    @try {
        const char *cn = object_getClassName(layer) ?: "";
        if (dc5IsFolderVisual(cn, isRoot, layer)) dc5RoundOneLayer(layer, layer.bounds);
        NSArray *subs = layer.sublayers ?: @[];
        for (NSUInteger i = 0; i < subs.count; i++) {
            CALayer *sub = [subs objectAtIndex:i];
            if ([sub isKindOfClass:[CALayer class]]) dc5FixLayerTree(sub, NO, depth + 1);
        }
    } @catch (NSException *e) {}
}

// ---- 遍历 UIView 树：全树直接写（新 layer 绝不漏）；每个 layer 由幂等去重 ----
static void dc5ApplyTree(UIView *root) {
    if (!root || ![root isKindOfClass:[UIView class]]) return;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 200;
        for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
            UIView *v = [queue objectAtIndex:i];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "";
            if (dc5IsFolderVisual(cn, (v == root), v.layer)) dc5RoundOneLayer(v.layer, v.bounds);
            dc5FixLayerTree(v.layer, NO, 0);
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// MTMaterialView 安全门：确认祖先是【打开后的文件夹背景】才动手，绝不误伤图标/通知/控制中心
static BOOL dc5IsInsideFolder(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    BOOL sawFolder = NO;
    @try {
        while (cur != nil && depth++ < 12) {
            const char *cn = object_getClassName(cur) ?: "";
            if (strstr(cn, "SBIcon") || strstr(cn, "SBFolderIcon") ||
                strstr(cn, "SBFloatyFolderScrollView") ||
                strstr(cn, "Legibility") || strstr(cn, "Label")) return NO;
            if (strstr(cn, "SBFloatyFolderBackgroundClipView") ||
                strstr(cn, "SBFolderBackgroundView") ||
                strstr(cn, "SBFloatyFolderView")) sawFolder = YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return sawFolder;
}

// ====================================================================
// Hooks —— 全部 %orig 之后再改，不吞掉系统/SnowBoard 原有逻辑。
// 只 hook 文件夹背景与开合动画链，绝不碰 App 图标/九宫格/角标/widget/图标大小。
// ====================================================================

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)cfg {
    id inst = %orig;
    if (inst) dc5ActiveFolderView = (UIView *)inst;
    return inst;
}
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; dc5ApplyTree((UIView *)self); }
- (void)setFrame:(CGRect)frame { %orig; dc5ApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; dc5ApplyTree((UIView *)self); }
%end

%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    dc5LogOnce(1 << 0, "DC5 5.0.1 active: setFloatyFolderCrossfadeFraction hook hit");
    dc5ActiveFolderIcon = (UIView *)self;
    UIView *fv = dc5ActiveFolderView;
    if (fv) dc5ApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    dc5ActiveFolderIcon = (UIView *)self;
    if (view) {
        dc5ActiveFolderView = (UIView *)view;
        dc5ApplyTree((UIView *)view);
    }
    dc5LogOnce(1 << 1, "DC5 5.0.1 active: prepareToCrossfadeWithFloatyFolderView hook hit");
}
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; dc5ApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; dc5ApplyTree((UIView *)self); }
%end

%hook MTMaterialView
- (void)layoutSubviews {
    %orig;
    UIView *me = (UIView *)self;
    if (dc5IsInsideFolder(me)) @try { dc5RoundOneLayer(me.layer, me.bounds); } @catch (NSException *e) {}
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    UIView *me = (UIView *)self;
    if (dc5IsInsideFolder(me)) @try { dc5RoundOneLayer(me.layer, bounds); } @catch (NSException *e) {}
}
%end

// 缩放动画逐帧核心：文件夹从图标放大到全屏 / 收回图标都走这里。
// 5.0.0 恢复逐帧重写（1.2.2 误删导致方圆形切换），靠幂等去重杜绝抖动/掉帧。
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    %orig;
    dc5LogOnce(1 << 2, "DC5 5.0.1 active: zoom animator frame hook hit");
    if (!dc5Enabled) return;
    UIView *fv = dc5ActiveFolderView;
    if (fv) dc5ApplyTree(fv);
}
%end

// SnowBoard 自定义文件夹窗口（若已 dlopen 则 %hook 生效；未加载则 Substrate 安全 no-op）
%hook SparkFolderWindow
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
%end

%ctor {
    %init;
    dc5ReloadPrefs(YES);
    dc5LastIconSize = dc5CurrentIconSize();  // 基线：装包时当前大小，避免首次刷新误触发
    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    if (nc) {
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refresh"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refreshAllIcons"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refreshComplete"), NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
    dc5LogOnce(1 << 3, "DC5 ctor: DesktopCustom 5.0.1 loaded into SpringBoard");
    dc5LogOnce(1 << 6, "DC5 5.0.1 fix: folder preview cache rebuild on icon size change");
}
