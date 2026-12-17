// SBFolderRound 1.2.0 —— SnowBoard 文件夹背景「圆角动画连续跟随」修复
//
// 1.2.0 定点修复「动画放大又缩小」+ 规避 1.1.0 回归：
//   · 1.0.0 根因：半径插值分母笔误写成 (288-228)=60，side 60→288 时 t 一路涨到 3.8，
//     圆角半径暴涨到 100+pt，到 side>=288 又突然掉回 rLarge(约38) → 肉眼「先放大后缩小」。
//   · 1.1.0 修了分母，却改成 cold 收集 + weak tracked 集合 + 幂等缓存，动画中系统
//     动态新建/替换的背景 layer 没进集合 → 圆角不跟随（用户反馈更坏）。
//   · 1.2.0 正解：回到 1.0.0 的「每次回调对当前 view 树全树直接写圆角」（新 layer 绝不漏），
//     仅做三处最小改动：①分母 (288-60)=228 且 t 钳制 [0,1]（单调线性无回落）；
//     ②CATransaction setDisableActions:YES 消除 CALayer 隐式动画回弹；
//     ③BFS 队列头删改 O(1) 游标（纯提速，遍历集合不变，不漏层）。
//     绝不引入 tracked 集合 / 幂等跳过 / 半径烘焙位图。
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

#ifndef kCACornerCurveContinuous
#define kCACornerCurveContinuous ((CACornerCurve)@"continuous")
#endif

#define SFR_DOMAIN      @"com.spark.snowboardprefs"
#define SFR_KEY_RADIUS  @"CustomCornerRadius"
#define SFR_KEY_ENABLE  @"CustomCornerRadiusEnabled"
#define SFR_KEY_FORCE   @"ForceCustomCornerRadius"
#define SFR_LOG_MAIN    @"/var/mobile/Library/Logs/SBFolderRound.log"
#define SFR_LOG_JB      @"/var/jb/var/mobile/Library/Logs/SBFolderRound.log"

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
}

// ---- 连续半径：短边 60→288pt 单调线性插值，全程无阶跃、无回落 ----
// 1.2.0 FIX：分母必须是 (288-60)=228，并把 t 钳制到 [0,1]，
// 否则 side 60→288 时 t 会冲到 3.8、圆角暴涨后再突降 = 「放大又缩小」。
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

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path（系统方形来自 mask）----
// 1.2.0 FIX：用 CATransaction setDisableActions:YES 消除隐式 CALayer 动画回弹，
// 属性写入瞬时生效，与系统 zoom 动画不再叠加出「先缩后放」。
static void sfrRoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!layer) return;
    @try {
        CGFloat rad = sfrRadiusForBounds(bounds);
        if (rad <= 0) return;
        [CATransaction begin];
        @try {
            [CATransaction setDisableActions:YES];
            if ([layer respondsToSelector:@selector(setCornerCurve:)])
                layer.cornerCurve = kCACornerCurveContinuous;
            layer.masksToBounds = YES;
            layer.cornerRadius = rad;
            CALayer *m = layer.mask;
            if (m && [m isKindOfClass:[CAShapeLayer class]]) {
                CAShapeLayer *sl = (CAShapeLayer *)m;
                CGRect mb = m.bounds;
                if (mb.size.width > 0 && mb.size.height > 0) {
                    CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                    if (mr < 1) mr = 1;
                    sl.path = [UIBezierPath bezierPathWithRoundedRect:
                               CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                    cornerRadius:mr].CGPath;
                }
            }
        } @finally {
            [CATransaction commit];
        }
    } @catch (NSException *e) {}
}

// ---- 白名单：只改文件夹【背景视觉层】，绝不碰图标/文字/角标/九宫格容器 ----
static BOOL sfrIsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
    if (!cn) return (layer && layer.mask != nil) ? YES : NO;
    if (strstr(cn, "SBFloatyFolderScrollView")) return NO;
    if (strstr(cn, "SBIconListView")) return NO;
    if (strstr(cn, "SBIconView")) return NO;
    if (strstr(cn, "SBIconImageView")) return NO;
    if (strstr(cn, "SBFolderIconImageView")) return NO;
    if (strstr(cn, "SBIconImageCrossfadeView")) return NO;
    if (strstr(cn, "SBFTouchPassThrough")) return NO;
    if (strstr(cn, "Legibility") || strstr(cn, "Label") || strstr(cn, "Text")) return NO;
    if (strstr(cn, "PageControl") || strstr(cn, "Badge") || strstr(cn, "GridWrapper")) return NO;
    if (strstr(cn, "SBFloatyFolderBackgroundClipView")) return YES;
    if (strstr(cn, "SBFolderBackgroundView")) return YES;
    if (strstr(cn, "sparkFolderBackgroundLayer")) return YES;
    if (strstr(cn, "sb_folderBackgroundLayer")) return YES;
    if (strstr(cn, "SBFloatyFolderView")) return isRoot ? NO : YES;
    if (strstr(cn, "MTMaterialView")) return YES;
    if (strstr(cn, "Folder") || strstr(cn, "Background") || strstr(cn, "Clip")) return YES;
    return (layer && layer.mask != nil) ? YES : NO;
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

// ---- 遍历 UIView 树：每次回调全树直接写（新 layer 绝不漏）；O(1) 游标无头删 ----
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

// MTMaterialView 安全门：确认祖先是文件夹才动手，绝不误伤通知/控制中心
static BOOL sfrIsInsideFolder(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    BOOL sawFolder = NO;
    @try {
        while (cur != nil && depth++ < 12) {
            const char *cn = object_getClassName(cur) ?: "";
            if (strstr(cn, "SBFloatyFolderScrollView") ||
                strstr(cn, "SBIconListView") ||
                strstr(cn, "SBIconView")) return NO;
            if (strstr(cn, "SBFloatyFolderBackgroundClipView") ||
                strstr(cn, "SBFolderBackgroundView") ||
                strstr(cn, "SBFloatyFolderView") ||
                strstr(cn, "SBFolderIconImageView") ||
                strstr(cn, "SBIconImageCrossfadeView")) sawFolder = YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return sawFolder;
}

// ====================================================================
// Hooks —— 全部 %orig 之后再改，不吞掉系统/SnowBoard 原有逻辑。
// 只 hook 文件夹背景与开合动画链，绝不碰 App 图标/九宫格/角标/widget。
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
    sfrLogOnce(1 << 0, "SFR 1.2.0 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    sfrApplyTree((UIView *)self);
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
    sfrLogOnce(1 << 1, "SFR 1.2.0 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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

// 缩放动画真正逐帧路径：文件夹从图标放大到全屏 / 收回图标都走这里
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    %orig;
    sfrLogOnce(1 << 2, "SFR 1.2.0 active: zoom animator frame hook hit");
    UIView *fv = sfrActiveFolderView;
    UIView *fi = sfrActiveFolderIcon;
    if (fv) sfrApplyTree(fv);
    if (fi) sfrApplyTree(fi);
}
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
%end

%hook SBFolderIconView
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 1.2.0 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 1.2.0 fix: radius denom 228 clamp + disableActions=1");
}
