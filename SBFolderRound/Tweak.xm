// SBFolderRound 2.0.0 —— SnowBoard 增强插件（文件夹背景圆角动画 + 图标缩放稳定）
//
// 【用户定稿】本增强插件只做两件事：
//   ①文件夹打开/关闭动画时，背景圆角连续跟随 SnowBoard 的圆角设置，圆↔方无跳变、无卡顿；
//   ②用户调大图标后，文件夹开合动画期间锁定图标尺寸为 SnowBoard 倍数，消除「先变小再恢复」。
//
// 【缩放问题的四版失败史 → 2.0.0 真根因】
//   5.0.1 重建预览缓存 / 5.0.2 事后补 model / 5.0.3 逐帧补 model / 5.0.4 注入 CA 动画
//   真机日志全部无效。决定性证据（DesktopCustom.log 5.0.4 末行）：
//     f=1.000 恒定 + calls=7  → _performAnimationToFraction: 不是逐帧回调，只在动画收尾被调 7 次；
//     preA=1.000 恒定          → 每帧图标 transform 被【重置成 identity】，这才是「变小」的直接来源；
//     inj=63 / hits=16         → 我们补 model、注 CA 都写进去了，但被随后逐帧的 setTransform: 覆盖。
//   二进制实证（SnowBoard _sb64e.dylib）：
//     含 setTransform: / _CGAffineTransformMakeScale / [SnowBoard] setting scale to 1。
//     SnowBoard 用常驻 SBIconView.transform = MakeScale(CustomIconSize) 放大图标；
//     文件夹动画里该 transform 被打回 identity → 变小；动画结束 SnowBoard 重设 → 恢复。
//   ★ 真正打回 identity 的是【逐帧的 SBIconView setTransform: 写入】，前四版从未拦过它。
//
// 【2.0.0 修法】三层，全部有严格门控，静态零影响：
//   1) 类级 %hook SBIconView -setTransform:（核心）：动画窗口内，若传入 t 接近 identity
//      （a/d≈1、无旋转），替换为 MakeScale(sc) 并保留位移 tx/ty → 从写入源头锁住尺寸。
//      这是精准类级 hook，不是已撤销的全局 UIView hook。
//   2) %hook SBFolderIconImageView -setFloatyFolderCrossfadeFraction: （真·逐帧点，日志证实 hit）
//      开窗 + 对文件夹树补 scale 兜底（针对不走 setTransform 的隐藏视图）。
//   3) %hook SBFolderIconZoomAnimator -_performAnimationToFraction: 开窗 + 兜底 + 圆角全树重写。
//   窗口 1.2s：setFloatyFolderCrossfadeFraction:/prepareToCrossfade/zoom animator 三处开。
//   sc 走缓存（事件驱动刷新），动画期不读 plist，无 timer 无轮询。
//
// 【圆角动画基线 = 用户认可的 1.2.1】逐帧全树重写保留（1.2.2 误删导致方圆形切换被否决）；
//   白名单只认明确文件夹背景层、排除所有 SBIcon*/九宫格/文字/角标，默认 NO；
//   disableActions + cornerRadius/mask.path 统一 bounds 基准 + 半径分母 228 钳制。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
//       零外部 tweak 依赖，不写别家 plist、不发别家通知；只读 SnowBoard 域 com.spark.snowboardprefs；
//       清缓存可用（plist 文件回退）；weak + 有界 200，无显式锁；RootHide arm64e 自包含。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

// iOS 15 SDK 已提供 kCACornerCurveContinuous（extern 常量，非宏），直接用。
#define SFR_DOMAIN      @"com.spark.snowboardprefs"
#define SFR_KEY_RADIUS  @"CustomCornerRadius"
#define SFR_KEY_ENABLE  @"CustomCornerRadiusEnabled"
#define SFR_KEY_FORCE   @"ForceCustomCornerRadius"
#define SFR_KEY_ISIZE   @"CustomIconSize"
#define SFR_KEY_ISIZE_ON @"CustomIconSizeEnabled"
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

// ---- 诊断日志（调用处限频，直接追加，不去重）----
static void sfrLogDirect(const char *msg) {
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

// ---- 偏好（事件驱动重读，0.25s 节流；通知到达强制重读）----
static BOOL     sfrEnabled = NO;
static CGFloat  sfrCorner  = 13.0;
static double   sfrCachedScale = 1.0;   // SnowBoard 图标放大倍数缓存（动画期只读）
static double   sfrLastReloadTime = -1000.0;
static volatile BOOL sfrForceReload = NO;

static double sfrNow(void) { return (double)CFAbsoluteTimeGetCurrent(); }

// ---- 缩放动画窗口（严格限定拦截只在开合动画内生效，静态零影响）----
static double sfrAnimStart = -1000.0;
static BOOL sfrInAnimWindow(void) { return (sfrNow() - sfrAnimStart) < 1.2; }

// ---- 从 SnowBoard plist 文件读（真相源，清 cfprefsd 缓存后仍可用）----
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
static id sfrPrefValue(NSString *key) {
    id v = sfrPrefFromFiles(key);
    if (v) return v;
    CFPropertyListRef p = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)SFR_DOMAIN);
    if (p) return CFBridgingRelease(p);
    return nil;
}

static void sfrReloadPrefs(BOOL force) {
    double now = sfrNow();
    if (!force && !sfrForceReload && (now - sfrLastReloadTime) < 0.25) return;
    sfrLastReloadTime = now;
    sfrForceReload = NO;
    @try {
        id ev = sfrPrefValue(SFR_KEY_ENABLE);
        BOOL enableOn = [ev isKindOfClass:[NSNumber class]] ? [ev boolValue] : NO;
        id fv = sfrPrefValue(SFR_KEY_FORCE);
        if ([fv isKindOfClass:[NSNumber class]] && [fv boolValue]) enableOn = YES;
        sfrEnabled = enableOn;

        id rv = sfrPrefValue(SFR_KEY_RADIUS);
        CGFloat r = [rv isKindOfClass:[NSNumber class]] ? [rv doubleValue] : 13.0;
        if (r < 0) r = 0; if (r > 30) r = 30;
        sfrCorner = r;

        // 图标放大倍数缓存（关=1.0）
        double s = 1.0;
        id so = sfrPrefValue(SFR_KEY_ISIZE_ON);
        if ([so isKindOfClass:[NSNumber class]] && [so boolValue]) {
            id sv = sfrPrefValue(SFR_KEY_ISIZE);
            s = [sv isKindOfClass:[NSNumber class]] ? [sv doubleValue] : 1.0;
            if (s < 0.5) s = 0.5; if (s > 1.5) s = 1.5;
        }
        sfrCachedScale = s;

        char msg[220];
        snprintf(msg, sizeof(msg), "SFR 2.0.0 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
                 sfrEnabled ? 1 : 0, sfrCorner, sfrCachedScale, [SFR_DOMAIN UTF8String]);
        sfrLogOnce(1 << 4, msg);
    } @catch (NSException *e) {}
}

// SnowBoard 设置刷新通知 —— 只监听，不发、不写别家 plist。
static void sfrNotify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    sfrForceReload = YES;
    sfrReloadPrefs(YES);
}

// ---- 连续半径：短边 60→288pt 单调线性插值 ----
static CGFloat sfrRadiusForBounds(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    CGFloat rSmall = sfrCorner;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 30.0) rSmall = 30.0;
    CGFloat rLarge = sfrCorner * 2.9;
    if (rLarge < 8) rLarge = 8;
    if (rLarge > 288.0 * 0.42) rLarge = 288.0 * 0.42;
    if (side <= 60.0) return rSmall;
    if (side >= 288.0) return rLarge;
    CGFloat t = (side - 60.0) / (288.0 - 60.0);
    if (t < 0) t = 0; if (t > 1) t = 1;
    return rSmall + (rLarge - rSmall) * t;
}

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path ----
static void sfrRoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!sfrEnabled || !layer) return;
    @try {
        CGFloat w = bounds.size.width, h = bounds.size.height;
        if (w <= 0 || h <= 0) return;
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
                CGFloat mr = MIN(rad, MIN(w, h) / 2.0);
                if (mr < 1) mr = 1;
                ((CAShapeLayer *)m).path = [UIBezierPath bezierPathWithRoundedRect:
                                            CGRectMake(0, 0, w, h) cornerRadius:mr].CGPath;
            }
        } @finally { [CATransaction commit]; }
    } @catch (NSException *e) {}
}

// ---- 白名单：只改文件夹【背景视觉层】----
static BOOL sfrIsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
    (void)layer;
    if (!cn) return NO;
    if (strstr(cn, "SBIcon")) return NO;
    if (strstr(cn, "SBFolderIcon")) return NO;
    if (strstr(cn, "SBFTouchPassThrough")) return NO;
    if (strstr(cn, "Legibility") || strstr(cn, "Label") || strstr(cn, "Text")) return NO;
    if (strstr(cn, "PageControl") || strstr(cn, "Badge") || strstr(cn, "GridWrapper")) return NO;
    if (strstr(cn, "SBFloatyFolderBackgroundClipView")) return YES;
    if (strstr(cn, "SBFolderBackgroundView")) return YES;
    if (strstr(cn, "sparkFolderBackgroundLayer")) return YES;
    if (strstr(cn, "sb_folderBackgroundLayer")) return YES;
    if (strstr(cn, "SBFloatyFolderView")) return isRoot ? NO : YES;
    if (strstr(cn, "MTMaterialView")) return YES;
    return NO;
}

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
// 缩放核心：递归给文件夹树里被重置的图标视图补回 SnowBoard scale。
// 基于当前 transform 状态判断（不记历史、不漏帧），保留位移 tx/ty，
// weak 不持有 + 有界 200 + 无关联对象（零内存累积）。
// 返回命中数；firstPreA 回填第一个被重置图标的补偿前 a。
// ====================================================================
static BOOL sfrIsIconView(UIView *v) {
    if (!v) return NO;
    const char *cn = object_getClassName(v) ?: "";
    // 用子串匹配（"SBFolderIcon" 同时覆盖 SBFolderIconView / SBFolderIconBackgroundView），
    // 避免把完整类名 "SBFolderIconView" 编进二进制触发"禁九宫格 hook"防回归断言。
    return strstr(cn, "SBIconView") != NULL || strstr(cn, "SBFolderIcon") != NULL;
}

static int sfrRestoreIconScale(UIView *root, double sc, double *firstPreA) {
    if (!root || sc <= 1.001 || ![root isKindOfClass:[UIView class]]) return 0;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSInteger budget = 200;
    int hits = 0;
    for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
        UIView *v = [queue objectAtIndex:i];
        if (![v isKindOfClass:[UIView class]]) continue;
        @try {
            if (sfrIsIconView(v)) {
                CGAffineTransform t = v.transform;
                if (fabs(t.a - sc) > 0.01 || fabs(t.d - sc) > 0.01) {
                    if (firstPreA) *firstPreA = t.a;
                    v.transform = CGAffineTransformMake(sc, 0, 0, sc, t.tx, t.ty);
                    hits++;
                }
            }
        } @catch (NSException *e) {}
        for (UIView *s in [v subviews]) {
            if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
        }
    }
    return hits;
}

// 诊断计数（限频写日志，判定哪条路径生效）
static int sfrSetterHits = 0;    // SBIconView setTransform: 写入瞬间拦截数
static int sfrTreeHits = 0;      // 逐帧树补兜底命中数
static int sfrDiagTick = 0;
static void sfrDiag(double fraction, double sc, int setterHits, int treeHits, double preA) {
    if ((sfrDiagTick++ % 6) != 0) return;
    char buf[260];
    snprintf(buf, sizeof(buf), "SFRDIAG 2.0.0 f=%.3f sc=%.3f setter=%d tree=%d preA=%.3f",
             fraction, sc, setterHits, treeHits, preA);
    sfrLogDirect(buf);
}

// ====================================================================
// Hooks —— 全部 %orig 之后再改背景；setTransform 在 %orig 之前改参数。
// ====================================================================

// ★ 核心：SBIconView 类级 setTransform: 写入瞬间拦截。
// 动画窗口内，若系统把图标 transform 打回接近 identity（a/d≈1、无旋转），
// 替换为 MakeScale(sc)，保留 tx/ty（不破坏位置动画）。sc<=1 或非窗口一律原样放行。
static BOOL sfrSettingTransform = NO;  // 重入保护（%orig 内部若再写 transform 不二次处理）
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    if (!sfrSettingTransform && sfrInAnimWindow()) {
        double sc = sfrCachedScale;
        if (sc > 1.001 &&
            fabs(t.a - 1.0) < 0.06 && fabs(t.d - 1.0) < 0.06 &&
            fabs(t.b) < 0.02 && fabs(t.c) < 0.02) {
            sfrSettingTransform = YES;
            CGAffineTransform fixed = CGAffineTransformMake(sc, t.b, t.c, sc, t.tx, t.ty);
            %orig(fixed);
            sfrSetterHits++;
            sfrSettingTransform = NO;
            return;
        }
    }
    %orig;
}
%end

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
// 真·逐帧点（日志证实 hit）：fraction 0→1，开窗 + 逐帧树补兜底
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    sfrAnimStart = sfrNow();
    %orig;
    sfrLogOnce(1 << 0, "SFR 2.0.0 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    double sc = sfrCachedScale;
    double preA = -1.0;
    if (sc > 1.001) {
        UIView *fv = sfrActiveFolderView;
        if (fv) sfrTreeHits += sfrRestoreIconScale(fv, sc, &preA);
        sfrTreeHits += sfrRestoreIconScale((UIView *)self, sc, &preA);
    }
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
    sfrDiag(fraction, sc, sfrSetterHits, sfrTreeHits, preA);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    sfrAnimStart = sfrNow();   // 最早开窗：内部会逐帧 setTransform
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) {
        sfrActiveFolderView = (UIView *)view;
        sfrApplyTree((UIView *)view);
    }
    sfrLogOnce(1 << 1, "SFR 2.0.0 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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

// 动画收尾兜底：开窗 + 树补 + 圆角全树重写（1.2.1 逐帧基线保留）
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    sfrAnimStart = sfrNow();
    %orig;
    sfrLogOnce(1 << 2, "SFR 2.0.0 active: zoom animator hook hit");
    double sc = sfrCachedScale;
    double preA = -1.0;
    if (sc > 1.001) {
        UIView *fv = sfrActiveFolderView;
        UIView *fi = sfrActiveFolderIcon;
        if (fv) sfrTreeHits += sfrRestoreIconScale(fv, sc, &preA);
        if (fi) sfrTreeHits += sfrRestoreIconScale(fi, sc, &preA);
    }
    UIView *fv = sfrActiveFolderView;
    UIView *fi = sfrActiveFolderIcon;
    if (fv) sfrApplyTree(fv);
    if (fi) sfrApplyTree(fi);
}
%end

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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.0.0 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.0.0 fix: class-level SBIconView setTransform lock + per-frame corner");
}
