// SBFolderRound 2.2.8 —— 恢复系统原生文件夹缩放动画 + 保留背景圆角连续跟随
//
// 【为什么从 2.2.7 回退到零 transform 干预（本次核心决策）】
//   2.2.0~2.2.7 八版一直在 hook transform（CA addAnimation + SBIconView setTransform），
//   试图消除"调大图标后开关文件夹图标缩放一下"。逐版实证结论：
//     · iOS 原生文件夹展开动画，会给图标跑一对【互逆补偿动画】：
//         transform   : from 1.040 -> to 1.000   （外层）
//         transform-2 : from 0.962 -> to 1.000   （内层）
//        1.040 × 0.962 ≈ 1.000 —— 两者相乘恒为 1，设计目的就是让图标视觉大小在
//        文件夹从主屏放大到全屏的整个过程中【保持恒定】。这是正确且必要的原生动画。
//     · 2.2.4 按"每层各自 model 稳态"锁（A=1.0 锁 1.0、B=1.04 锁 1.04），等于把
//       1.04 放大态固化 → 失败。
//     · 2.2.7 把所有 transform 动画 + model 一律钉死 1.000，把互逆对拆散 →
//       文件夹展开变成"直接跳到全屏"的生硬直跳（真机视频实证，用户明确否决）。
//   正解（本版）：不再写任何 transform 值，把缩放动画 100% 交还系统原生补偿对；
//   本 tweak 只做它本分的事——文件夹背景圆角连续跟随。并用只读诊断日志实证
//   原生补偿动画完整在跑、图标未被干预（SFRXFRM3/SFRANIM3/SFRTREE3）。
//
// 只做一件事：文件夹打开/关闭动画过程中，背景圆角连续跟随 SnowBoard 的圆角设置，
// 圆↔方无跳变、无回弹、无卡顿。绝不改 App 图标 / 九宫格 / 角标 / widget / 图标大小 / transform。
//
// 圆角真相源：com.spark.snowboardprefs（CustomCornerRadiusEnabled + CustomCornerRadius）。
// CFPreferencesCopyAppValue + 真实 plist 文件回退（清缓存后仍可用）。设置变更时只监听通知。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
// 零外部 tweak 依赖，不写别家 plist、不发别家通知；纯事件驱动无 timer 无轮询；
// 不自动 respring；无显式锁、weak + 有界；RootHide arm64e 自包含。
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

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

// ---- 直接日志（诊断用，外部已限频）----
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

// ---- 偏好（事件驱动重读，0.25s 节流；通知到达可强制重读）----
static BOOL     sfrEnabled = NO;
static CGFloat  sfrCorner  = 13.0;
static double   sfrLastReloadTime = -1000.0;
static volatile BOOL sfrForceReload = NO;

static double sfrNow(void) {
    return (double)CFAbsoluteTimeGetCurrent();
}

// 诊断窗口：开合动画期间限频采样，窗口外零开销
static double sfrDiagUntil = 0.0;
static double sfrDiagLastTree = 0.0;
static int    sfrDiagAnimTick = 0;
static int    sfrDiagXfrmTick = 0;
static void sfrMarkDiag(void) {
    double until = sfrNow() + 1.5;
    if (until > sfrDiagUntil) sfrDiagUntil = until;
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
        if (r < 0) r = 0;
        if (r > 30) r = 30;
        sfrCorner = r;
        char msg[200];
        snprintf(msg, sizeof(msg), "SFR 2.2.8 PREFS enabled=%d corner=%.1f (domain=%s)",
                 sfrEnabled ? 1 : 0, sfrCorner, [SFR_DOMAIN UTF8String]);
        sfrLogOnce(1 << 4, msg);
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

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path（幂等）----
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

// ---- 递归处理 CALayer 子树 ----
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

// ---- 遍历 UIView 树：全树直接写；每个 layer 由 sfrRoundOneLayer 幂等去重 ----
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
        // 只读诊断：开窗期间每 0.25s 记录一次 Icon 的 model vs presentation scale。
        // 若原生互逆补偿在跑，pres 会在 0.962~1.040 之间平滑取值，model 恒为稳态。
        double nd = sfrNow();
        if (nd < sfrDiagUntil && (nd - sfrDiagLastTree) > 0.25) {
            sfrDiagLastTree = nd;
            int shown = 0;
            for (UIView *v in queue) {
                if (![v isKindOfClass:[UIView class]]) continue;
                const char *cn = object_getClassName(v) ?: "";
                if (!strstr(cn, "SBIconView")) continue;
                double ma = v.transform.a;
                CALayer *pl = v.layer.presentationLayer;
                double pa = pl ? pl.transform.m11 : -999.0;
                char db[200];
                snprintf(db, sizeof(db), "SFRTREE3 cls=%s model=%.3f pres=%.3f", cn, ma, pa);
                sfrLogDirect(db);
                if (++shown >= 4) break;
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
// Hooks —— 全部 %orig 之后再改圆角，不吞掉系统/SnowBoard 原有逻辑。
// 本版【不再 hook CALayer addAnimation、不再 hook SBIconView setTransform】，
// 缩放动画完全交还系统原生互逆补偿对（transform 1.040→1.000 / transform-2 0.962→1.000）。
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
    sfrMarkDiag();
    %orig;
    sfrLogOnce(1 << 0, "SFR 2.2.8 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    sfrMarkDiag();
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) { sfrActiveFolderView = (UIView *)view; sfrApplyTree((UIView *)view); }
    sfrLogOnce(1 << 1, "SFR 2.2.8 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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

// 缩放动画驱动点（只读诊断）：记录原生补偿动画的 from/to，绝不修改。
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    sfrMarkDiag();
    %orig;
    sfrLogOnce(1 << 2, "SFR 2.2.8 active: zoom animator hook hit (transform untouched)");
    if (sfrActiveFolderView) sfrApplyTree((UIView *)sfrActiveFolderView);
}
%end

// 只读诊断：记录原生 transform 动画，确认互逆补偿对在跑（不改任何值）。
%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    if (anim && key && sfrNow() < sfrDiagUntil && ((sfrDiagAnimTick++ % 32) == 0)) {
        @try {
            NSString *kp = [(id)anim keyPath];
            if (kp && [kp rangeOfString:@"transform"].location != NSNotFound &&
                [anim isKindOfClass:[CABasicAnimation class]]) {
                CABasicAnimation *ba = (CABasicAnimation *)anim;
                id d = [self delegate];
                const char *ocn = d ? object_getClassName(d) : object_getClassName(self);
                if (ocn && strstr(ocn, "SBIcon")) {
                    id f = [ba fromValue], t = [ba toValue];
                    double fs = [f isKindOfClass:[NSNumber class]] ? [f doubleValue] : -999.0;
                    double ts = [t isKindOfClass:[NSNumber class]] ? [t doubleValue] : -999.0;
                    char buf[200];
                    snprintf(buf, sizeof(buf), "SFRANIM3 owner=%s key=%s from=%.3f to=%.3f (READ-ONLY)",
                             ocn, [key UTF8String] ?: "?", fs, ts);
                    sfrLogDirect(buf);
                }
            }
        } @catch (NSException *e) {}
    }
    %orig;
}
%end

// 只读诊断：记录 SBIconView 原生 setTransform 写入（不改任何值）。
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    if (sfrNow() < sfrDiagUntil && ((sfrDiagXfrmTick++ % 64) == 0)) {
        char buf[160];
        snprintf(buf, sizeof(buf), "SFRXFRM3 a=%.3f (READ-ONLY)", t.a);
        sfrLogDirect(buf);
    }
    %orig;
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.2.8 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.2.8 FIX: restore native transform compensation (transform 1.040->1.000 / transform-2 0.962->1.000); ZERO transform writes; round-only");
}
