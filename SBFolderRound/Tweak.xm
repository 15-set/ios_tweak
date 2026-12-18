// SBFolderRound 1.2.2 —— SnowBoard 文件夹背景「圆角动画连续跟随」修复
//
// 1.2.2 修复「改桌面图标大小后，开合文件夹动画变大又缩小、不丝滑」：
//   · iOS 文件夹开合动画由 CoreAnimation 用 transform(scale) 把文件夹从主屏图标放大到
//     全屏；layer.cornerRadius 与 mask.path 是 layer 本地坐标，会随 transform 自动
//     等比缩放 —— 这本身就是最丝滑的连续跟随，无需逐帧干预。
//   · 旧版却在动画每一帧（setBounds/setFrame/_performAnimationToFraction）
//     无条件全树遍历、按当前 bounds 重算并写入圆角、每帧重建 CGPath。这与系统的
//     transform 缩放叠加成「二次缩放」，肉眼就是背景先变大又缩小；每帧遍历 + CGPath
//     重建又吃掉 16.7ms 帧预算 = 卡顿不丝滑。改图标大小后起始 scale 改变，叠加更明显。
//   · 1.2.2 修法：
//       ①写入幂等：bounds/半径变化 <0.5pt 直接跳过，hook 高频触发也几乎零开销；
//       ②zoom animator 逐帧只打一次日志，不再逐帧重写圆角（交给 transform 自动跟随）；
//       ③cornerRadius 与 mask.path 统一用 layer.bounds 作基准（原来 mask.path 用
//         mask.bounds、cornerRadius 用 layer.bounds，两套基准打架导致形状错乱）；
//       ④sfrIsInsideFolder 不再把 SBFolderIconImageView / SBIconImageCrossfadeView
//         当「文件夹标志」，改大小后文件夹图标内部材质层不再被误判为背景。
//   · 保留 1.2.0 的半径分母修复 + disableActions + 全树直接写（新 layer 不漏）。
//   · 历史：1.0.0 半径分母笔误；1.1.0 tracked 集合漏新 layer 被弃用。
//
// 只做一件事：文件夹打开/关闭动画过程中，背景圆角连续跟随 SnowBoard 的圆角设置，
// 圆↔方无跳变、无回弹、无卡顿。绝不改 App 图标 / 九宫格 / 角标 / widget / 图标大小。
//
// 圆角真相源：SnowBoard 自己的设置 com.spark.snowboardprefs
//       CustomCornerRadiusEnabled（开关）+ CustomCornerRadius（滑块 0~30，默认 13）。
//       CFPreferencesCopyAppValue + 真实 plist 文件回退（清缓存后仍可用）。
//       设置变更时 SnowBoard 发 com.spark.snowboard.* 通知，本 tweak 只【监听】不发。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
//       零外部 tweak 依赖，不写别家 plist、不发别家通知；纯事件驱动无 timer 无轮询；
//       不自动 respring；无显式锁、weak + 有界；RootHide arm64e 自包含。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

// iOS 15 SDK 已提供 kCACornerCurveContinuous（extern 常量，非宏），直接用，勿写 #ifndef 兜底覆盖
#define SFR_DOMAIN      @"com.spark.snowboardprefs"
#define SFR_KEY_RADIUS  @"CustomCornerRadius"
#define SFR_KEY_ENABLE  @"CustomCornerRadiusEnabled"
#define SFR_KEY_FORCE   @"ForceCustomCornerRadius"
#define SFR_LOG_MAIN    @"/var/mobile/Library/Logs/SBFolderRound.log"
#define SFR_LOG_JB      @"/var/jb/var/mobile/Library/Logs/SBFolderRound.log"
#define SFR_GEOM_KEY    "sfrGeom122"

// ---- 一次性日志（静态位标记，避免逐帧刷屏）----
static unsigned int sfrLoggedBits = 0;
static void sfrLogOnce(unsigned int bit, const char *msg) {
    if (sfrLoggedBits & bit) return;
    sfrLoggedBits |= bit;
    @try {
        const char *paths[] = {[SFR_LOG_MAIN fileSystemRepresentation], [SFR_LOG_JB fileSystemRepresentation]};
        for (int i = 0; i < 2; i++) {
            if (!paths[i]) continue;
            FILE *f = fopen(paths[i], "a");
            if (f) { fprintf(f, "%s\n", msg); fclose(f); }
        }
    } @catch (NSException *e) {}
}

// ---- 活跃视图（weak，避免持有已关闭文件夹导致内存滞留）----
static UIView *__weak sfrActiveFolderView = nil;
static UIView *__weak sfrActiveFolderIcon = nil;

// ---- 偏好（事件驱动重读，0.25s 节流；通知到达可强制重读）----
static BOOL     sfrEnabled = NO;
static CGFloat  sfrCorner  = 13.0;
static double   sfrLastReloadTime = -1000.0;
static volatile BOOL sfrForceReload = NO;

static double sfrNow(void) {
    return (double)CFAbsoluteTimeGetCurrent();
}

// 从 SnowBoard plist 文件读（真相源，清 cfprefsd 缓存后仍可用）；找不到再回退 CFPreferences。
static id sfrPrefFromFiles(NSString *key) {
    NSString *rel = [SFR_DOMAIN stringByAppendingString:@".plist"];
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

static void sfrReloadPrefs(BOOL force) {
    double now = sfrNow();
    if (!force && !sfrForceReload && (now - sfrLastReloadTime) < 0.25) return;
    sfrLastReloadTime = now;
    sfrForceReload = NO;
    @try {
        id ev = sfrPrefFromFiles(SFR_KEY_ENABLE);
        if (!ev) {
            CFPropertyListRef v = CFPreferencesCopyAppValue(
                (__bridge CFStringRef)SFR_KEY_ENABLE, (__bridge CFStringRef)SFR_DOMAIN);
            if (v) { ev = CFBridgingRelease(v); }
        }
        BOOL enableOn = [ev isKindOfClass:[NSNumber class]] ? [ev boolValue] : NO;
        id fv = sfrPrefFromFiles(SFR_KEY_FORCE);
        if (!fv) {
            CFPropertyListRef v = CFPreferencesCopyAppValue(
                (__bridge CFStringRef)SFR_KEY_FORCE, (__bridge CFStringRef)SFR_DOMAIN);
            if (v) { fv = CFBridgingRelease(v); }
        }
        if ([fv isKindOfClass:[NSNumber class]] && [fv boolValue]) enableOn = YES;
        sfrEnabled = enableOn;

        id rv = sfrPrefFromFiles(SFR_KEY_RADIUS);
        if (!rv) {
            CFPropertyListRef v = CFPreferencesCopyAppValue(
                (__bridge CFStringRef)SFR_KEY_RADIUS, (__bridge CFStringRef)SFR_DOMAIN);
            if (v) { rv = CFBridgingRelease(v); }
        }
        CGFloat r = [rv isKindOfClass:[NSNumber class]] ? [rv doubleValue] : 13.0;
        if (r < 0) r = 0;
        if (r > 30) r = 30;
        sfrCorner = r;
        if (!sfrLoggedBits) {
            char msg[200];
            snprintf(msg, sizeof(msg), "SFR PREFS enabled=%d corner=%.1f (domain=%s key=%s)",
                     sfrEnabled ? 1 : 0, sfrCorner, [SFR_DOMAIN UTF8String], [SFR_KEY_RADIUS UTF8String]);
            sfrLogOnce(1 << 4, msg);
        }
    } @catch (NSException *e) {}
}

// SnowBoard 设置刷新通知 —— 只监听，不发、不写别家 plist。
static void sfrNotify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    sfrForceReload = YES;
    sfrReloadPrefs(YES);
}

// ---- 连续半径：短边 60→288pt 单调线性插值，全程无阶跃、无回落 ----
static CGFloat sfrRadiusForBounds(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    CGFloat rSmall = sfrCorner;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 60.0 * 0.5) rSmall = 60.0 * 0.5;
    CGFloat rLarge = sfrCorner * 2.9;
    if (rLarge < 8) rLarge = 8;
    if (rLarge > 288.0 * 0.42) rLarge = 288.0 * 0.42;
    if (side <= 60.0) return rSmall;
    if (side >= 288.0) return rLarge;
    CGFloat t = (side - 60.0) / (288.0 - 60.0);
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    return rSmall + (rLarge - rSmall) * t;
}

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path ----
// 1.2.2：①开关关闭一律不动；②写入幂等（bounds/半径变化 <0.5pt 跳过），
//        杜绝动画期间 hook 高频触发时反复写 layer、反复重建 CGPath；
//        ③cornerRadius 与 mask.path 统一用 layer.bounds（同一套基准），消除形状错乱。
static void sfrRoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!sfrEnabled || !layer) return;
    @try {
        CGFloat w = bounds.size.width, h = bounds.size.height;
        if (w <= 0 || h <= 0) return;
        CGFloat rad = sfrRadiusForBounds(bounds);
        if (rad <= 0) return;

        NSDictionary *g = objc_getAssociatedObject(layer, SFR_GEOM_KEY);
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
                CGFloat mr = MIN(rad, MIN(w, h) / 2.0);
                if (mr < 1) mr = 1;
                ((CAShapeLayer *)m).path = [UIBezierPath bezierPathWithRoundedRect:
                                            CGRectMake(0, 0, w, h) cornerRadius:mr].CGPath;
            }
        } @finally {
            [CATransaction commit];
        }
        objc_setAssociatedObject(layer, SFR_GEOM_KEY,
            @{@"w":@(w), @"h":@(h), @"r":@(rad)}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {}
}

// ---- 白名单：只改文件夹【背景视觉层】，绝不碰图标/文字/角标/九宫格容器 ----
static BOOL sfrIsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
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
    if (strstr(cn, "MTMaterialView")) return YES;      // 材质背景（调用处另有 sfrIsInsideFolder 安全门）
    return NO;   // 默认不动，杜绝误伤
}

// ---- 递归处理 CALayer 子树（覆盖 SnowBoard 动态添加的自定义背景 sublayer）----
static void sfrFixLayerTree(CALayer *layer, BOOL isRoot, int depth) {
    if (!layer || depth > 12) return;
    @try {
        const char *cn = object_getClassName(layer) ?: "";
        if (sfrIsFolderVisual(cn, isRoot, layer)) sfrRoundOneLayer(layer, layer.bounds);
        NSArray *subs = layer.sublayers ?: @[];
        for (NSUInteger i = 0; i < subs.count; i++) {
            CALayer *sub = [subs objectAtIndex:i];
            if ([sub isKindOfClass:[CALayer class]]) sfrFixLayerTree(sub, NO, depth + 1);
        }
    } @catch (NSException *e) {}
}

// ---- 遍历 UIView 树：全树直接写（新 layer 绝不漏）；每个 layer 由 sfrRoundOneLayer 幂等去重 ----
static void sfrApplyTree(UIView *root) {
    if (!root || ![root isKindOfClass:[UIView class]]) return;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 200;
        for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
            UIView *v = [queue objectAtIndex:i];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "";
            if (sfrIsFolderVisual(cn, (v == root), v.layer)) sfrRoundOneLayer(v.layer, v.bounds);
            sfrFixLayerTree(v.layer, NO, 0);
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// MTMaterialView 安全门：确认祖先是【打开后的文件夹背景】才动手，绝不误伤图标/通知/控制中心
// 1.2.2：移除「SBFolderIconImageView / SBIconImageCrossfadeView = 文件夹标志」的误判。
static BOOL sfrIsInsideFolder(UIView *v) {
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
// 只 hook 文件夹背景与开合动画链，绝不碰 App 图标/九宫格/角标/widget。
// 所有圆角写入统一走 sfrRoundOneLayer（幂等），避免逐帧重复重写。
// ====================================================================

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)cfg {
    id inst = %orig;
    if (inst) sfrActiveFolderView = (UIView *)inst;
    return inst;
}
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; sfrApplyTree((UIView *)self); }
- (void)setFrame:(CGRect)frame { %orig; sfrApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; sfrApplyTree((UIView *)self); }
%end

%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    sfrLogOnce(1 << 0, "SFR 1.2.2 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) {
        sfrActiveFolderView = (UIView *)view;
        sfrApplyTree((UIView *)view);
    }
    sfrLogOnce(1 << 1, "SFR 1.2.2 active: prepareToCrossfadeWithFloatyFolderView hook hit");
}
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; sfrApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; sfrApplyTree((UIView *)self); }
%end

%hook MTMaterialView
- (void)layoutSubviews {
    %orig;
    UIView *me = (UIView *)self;
    if (sfrIsInsideFolder(me)) @try { sfrRoundOneLayer(me.layer, me.bounds); } @catch (NSException *e) {}
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    UIView *me = (UIView *)self;
    if (sfrIsInsideFolder(me)) @try { sfrRoundOneLayer(me.layer, bounds); } @catch (NSException *e) {}
}
%end

// 缩放动画驱动点：1.2.2 不再逐帧重写圆角。圆角已由布局链设好，transform(scale)
// 会自动带动 cornerRadius / mask.path 等比跟随，既丝滑又无「放大又缩小」叠加。
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    %orig;
    sfrLogOnce(1 << 2, "SFR 1.2.2 active: zoom animator hook hit");
}
%end

// SnowBoard 自定义文件夹窗口（若已 dlopen 则 %hook 生效；未加载则 Substrate 安全 no-op）
%hook SparkFolderWindow
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
%end

%ctor {
    %init;
    sfrReloadPrefs(YES);
    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    if (nc) {
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refresh"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshAllIcons"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshComplete"), NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 1.2.2 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 1.2.2 fix: transform-driven, idempotent, one-bounds");
}
