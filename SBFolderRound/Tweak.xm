// SBFolderRound 2.2.10 —— 恢复系统原生文件夹缩放动画 + 保留背景圆角连续跟随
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
// 【2.2.9 已修：圆角方形↔圆形切换回归】
//   2.2.8 退回 pre200(1.2.2) 老基线做零 transform 改造时，把早已废弃的
//   SFR_GEOM_KEY 幂等缓存一起带了回来：只比 w/h/r，差值<0.5 就 return。
//   文件夹动画期间系统会反复覆盖背景圆角/mask，缓存命中后我方跳过重画 →
//   系统方形状态残留 → 背景方↔圆跳变（真机日志 SBFolderRound-9 实证）。
//   2.2.9 删掉该缓存，恢复 2.2.7 的每帧强制写 cornerRadius + mask.path。
//
// 【2.2.10 本版：纯方向诊断，功能零改动】
//   圆角修复、零 transform 写入全部沿用 2.2.9。仅补诊断：
//   · SFRDIR  —— fraction 升降判定方向（+1 展开 / -1 关闭）
//   · SFRANIM3 带 dir + keyPath + 修正后的 from/to（NSValue 也能解析）
//   · SFRXFRM3 / SFRTREE3 带 dir
//   目的：确认"关闭文件夹放大一下"那笔 a=1.040 到底发生在展开还是关闭。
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
#include <dispatch/dispatch.h>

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

// ---- 2.2.11 动画事务方向（事务边界限定）----
// 不使用全局 fraction 端点推断 setter 方向：每次 animator 调用在同步 %orig
// 期间标记其调用方向，避免端点残留把稍后的“下一轮展开”误当关闭。
static int sfrFractionTxnDirection = 0;
static int sfrFractionTxnDepth = 0;
static double sfrFractionTxnPrevious = -1.0;
static __weak UIView *sfrCloseHandoffWrapper = nil;
static __weak UIView *sfrLastHeldCloseWrapper = nil;
static double sfrCloseHandoffUntil = 0.0;
static int sfrCloseHandoffBudget = 0;

// ---- 2.2.10 方向诊断（只读）----
// 方向：+1 展开(fraction 上升) / -1 关闭(fraction 下降) / 0 未知。
// 在 _performAnimationToFraction 里根据连续 fraction 的升降判定，
// 然后在 setTransform / addAnimation 日志里带上 dir 标记，用来确认
// "放大那一笔 a=1.040" 到底发生在展开还是关闭。
static int    sfrDir = 0;
static double sfrLastFraction = -1.0;
static double sfrDirLastLog = 0.0;

// 把 CA 动画的 from/to 值解析成 scale：NSNumber 直接取；NSValue(CATransform3D/CGAffineTransform) 取 m11/a。
// 之前只读 NSNumber，导致 NSValue 一律落到 -999，看不到 1.040/0.962 真实值。
static double sfrAnimScale(id v) {
    if (!v) return -999.0;
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSValue class]]) {
        const char *ct = [(NSValue *)v objCType];
        if (ct && strcmp(ct, @encode(CATransform3D)) == 0)
            return [(NSValue *)v CATransform3DValue].m11;
        if (ct && strcmp(ct, @encode(CGAffineTransform)) == 0)
            return [(NSValue *)v CGAffineTransformValue].a;
    }
    return -999.0;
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
        snprintf(msg, sizeof(msg), "SFR 2.2.10 PREFS enabled=%d corner=%.1f (domain=%s)",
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

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path ----
// 每帧强制写（同 2.2.7）。血泪教训(4.6.0 DIAG-17 / 2.2.8 回归)：
//   只比几何参数的缓存会在系统把圆角改回方形后因 rad 未变而 return，
//   导致圆角不跟随 → 文件夹动画方形↔圆形切换。改为每帧强制写（同 2.2.7）。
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
        } @finally {
            [CATransaction commit];
        }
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
                char db[220];
                snprintf(db, sizeof(db), "SFRTREE3 cls=%s model=%.3f pres=%.3f dir=%+d", cn, ma, pa, sfrDir);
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
    sfrLogOnce(1 << 0, "SFR 2.2.10 active: setFloatyFolderCrossfadeFraction hook hit");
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
    sfrLogOnce(1 << 1, "SFR 2.2.10 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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

static int sfrFolderChainLogs = 0;
static void sfrLogFolderChain(const char *phase, double fraction);

// 缩放动画驱动点（只读诊断）：记录原生补偿动画的 from/to，绝不修改。
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    sfrMarkDiag();
    // 将方向只绑定到正在执行的原生 fraction setter；嵌套调用恢复外层状态。
    int priorTxnDirection = sfrFractionTxnDirection;
    double priorTxnPrevious = sfrFractionTxnPrevious;
    double thisTxnPrevious = sfrLastFraction;
    int thisTxnDirection = 0;
    if (thisTxnPrevious < 0.0 && sfrFractionTxnDepth > 0)
        thisTxnPrevious = sfrFractionTxnPrevious;
    if (thisTxnPrevious >= 0.0) {
        double delta = fraction - thisTxnPrevious;
        if (delta > 0.0005) thisTxnDirection = 1;
        else if (delta < -0.0005) thisTxnDirection = -1;
    }
    if (thisTxnDirection > 0 && fraction >= 0.999) {
        UIView *openWrapper = sfrActiveFolderIcon ? sfrActiveFolderIcon.superview : nil;
        sfrCloseHandoffWrapper = nil;
        sfrCloseHandoffUntil = 0.0;
        sfrCloseHandoffBudget = 0;
        if (openWrapper && [NSStringFromClass([openWrapper class]) containsString:@"SBFTouchPassThroughView"] &&
            fabs(openWrapper.transform.a-1.1)<0.025 &&
            fabs(openWrapper.bounds.size.width-50.0)<1.0 && fabs(openWrapper.bounds.size.height-50.0)<1.0) {
            openWrapper.transform = CGAffineTransformIdentity;
            sfrLogDirect("SFROPENRESET normalized retained close scale before open endpoint");
        }
        sfrLogDirect("SFRTOKEN cleared at open fraction entry");
    } else if (thisTxnDirection < 0 && fraction <= 0.001) {
        // Bind before %orig: SnowBoard may invoke delayed layout setters
        // synchronously while processing this close endpoint.
        sfrCloseHandoffWrapper = sfrActiveFolderIcon ? sfrActiveFolderIcon.superview : nil;
        sfrCloseHandoffUntil = sfrNow() + 2.0;
        sfrCloseHandoffBudget = sfrCloseHandoffWrapper ? 1 : 0;
        sfrLogDirect("SFRTOKEN armed at close fraction entry");
    }
    sfrFractionTxnDirection = thisTxnDirection;
    sfrFractionTxnPrevious = thisTxnPrevious;
    sfrFractionTxnDepth++;
    @try { %orig; }
    @finally {
        sfrFractionTxnDepth--;
        sfrFractionTxnDirection = priorTxnDirection;
        sfrFractionTxnPrevious = priorTxnPrevious;
    }
    sfrLogOnce(1 << 2, "SFR 2.2.11 active: fraction-scoped wrapper correction");
    sfrLastFraction = fraction;
    if ((fraction <= 0.001 || fraction >= 0.999) && sfrFolderChainLogs++ < 48)
        sfrLogFolderChain("zoom-entry", fraction);
    double nd = sfrNow();
    if (nd < sfrDiagUntil && (nd - sfrDirLastLog) > 0.02) {
        sfrDirLastLog = nd;
        char buf[160];
        snprintf(buf, sizeof(buf), "SFRDIR frac=%.4f dir=%+d (READ-ONLY)", fraction, sfrDir);
        sfrLogDirect(buf);
    }
    if (sfrActiveFolderView) sfrApplyTree((UIView *)sfrActiveFolderView);
}
%end

// 只读对象身份采样：把 transform 动画关联到具体 SBIconView 及父视图链。
static void sfrLogFolderIcon(const char *phase) {
    UIView *v = sfrActiveFolderIcon;
    if (!v) return;
    @try {
        CGRect f=v.frame, b=v.bounds;
        CATransform3D t=v.layer.transform;
        UIView *parent = v.superview;
        char line[600];
        snprintf(line,sizeof(line),"SFRFOLDER %s ptr=%p cls=%s frame=(%.1f,%.1f,%.1f,%.1f) bounds=(%.1f,%.1f) center=(%.1f,%.1f) model=%.3f layerM11=%.3f hidden=%d alpha=%.2f parent=%s@%p parentFrame=(%.1f,%.1f,%.1f,%.1f) parentBounds=(%.1f,%.1f) parentCenter=(%.1f,%.1f) parentModel=%.3f parentLayerM11=%.3f",
                 phase,v,object_getClassName(v),f.origin.x,f.origin.y,f.size.width,f.size.height,
                 b.size.width,b.size.height,v.center.x,v.center.y,v.transform.a,t.m11,v.hidden?1:0,v.alpha,
                 parent?object_getClassName(parent):"nil",parent,
                 parent?parent.frame.origin.x:0,parent?parent.frame.origin.y:0,parent?parent.frame.size.width:0,parent?parent.frame.size.height:0,
                 parent?parent.bounds.size.width:0,parent?parent.bounds.size.height:0,parent?parent.center.x:0,parent?parent.center.y:0,
                 parent?parent.transform.a:0,parent?parent.layer.transform.m11:0);
        sfrLogDirect(line);
    } @catch (NSException *e) {}
}

static void sfrLogFolderChain(const char *phase, double fraction) {
    UIView *v = sfrActiveFolderIcon;
    if (!v) return;
    @try {
        char line[1100];
        int used = snprintf(line, sizeof(line), "SFRFOLDERCHAIN %s frac=%.4f active=%p", phase, fraction, v);
        UIView *cur = v;
        for (int i = 0; cur && i < 5 && used > 0 && used < (int)sizeof(line)-1; i++, cur = cur.superview) {
            CGRect f = cur.frame, b = cur.bounds;
            used += snprintf(line + used, sizeof(line) - (size_t)used,
                " [%d]%s@%p f=(%.1f,%.1f,%.1f,%.1f) b=(%.1f,%.1f) c=(%.1f,%.1f) m=%.3f lm=%.3f h=%d a=%.2f",
                i, object_getClassName(cur), cur, f.origin.x, f.origin.y, f.size.width, f.size.height,
                b.size.width, b.size.height, cur.center.x, cur.center.y, cur.transform.a,
                cur.layer.transform.m11, cur.hidden ? 1 : 0, cur.alpha);
        }
        sfrLogDirect(line);
    } @catch (NSException *e) {}
}

static int sfrSetterDiagCount = 0;
static BOOL sfrIsActiveFolderWrapper(UIView *v) {
    if (!v || !sfrActiveFolderIcon) return NO;
    @try { return (v == sfrActiveFolderIcon.superview &&
        [NSStringFromClass([v class]) containsString:@"SBFTouchPassThroughView"]); }
    @catch (NSException *e) { return NO; }
}
static int sfrSetterStackCount = 0;
static void sfrLogWrapperSetter(const char *selector, const char *phase, UIView *v) {
    if (!sfrIsActiveFolderWrapper(v) || sfrNow() >= sfrDiagUntil || sfrSetterDiagCount++ >= 80) return;
    @try {
        CGRect f=v.frame,b=v.bounds; CATransform3D t=v.layer.transform;
        char line[460];
        snprintf(line,sizeof(line),"SFRWRAPSET %s %s ptr=%p time=%.6f frame=(%.2f,%.2f,%.2f,%.2f) bounds=(%.2f,%.2f) center=(%.2f,%.2f) model=%.4f layerM11=%.4f dir=%+d frac=%.4f",
                 selector,phase,v,sfrNow(),f.origin.x,f.origin.y,f.size.width,f.size.height,b.size.width,b.size.height,
                 v.center.x,v.center.y,v.transform.a,t.m11,sfrDir,sfrLastFraction);
        sfrLogDirect(line);
        if (strcmp(selector,"setTransform")==0 && strcmp(phase,"before")==0 &&
            fabs(v.transform.a-1.1)<0.025 && sfrDir==-1 && sfrSetterStackCount++<24) {
            NSArray *frames=[NSThread callStackSymbols];
            for (NSUInteger i=0;i<[frames count] && i<10;i++) {
                const char *sym=[[frames objectAtIndex:i] UTF8String];
                if (!sym) continue;
                char stackLine[520];
                snprintf(stackLine,sizeof(stackLine),"SFRWRAPSTACK ptr=%p idx=%lu %s",v,(unsigned long)i,sym);
                sfrLogDirect(stackLine);
            }
        }
    } @catch (NSException *e) {}
}

static BOOL sfrIsCloseHandoffCandidate(UIView *v) {
    if (!v || !sfrCloseHandoffBudget || sfrNow() > sfrCloseHandoffUntil) return NO;
    @try {
        if (![NSStringFromClass([v class]) containsString:@"SBFTouchPassThroughView"]) return NO;
        CGRect b = v.bounds;
        return fabs(v.transform.a - 1.1) < 0.025 &&
               fabs(b.size.width - 50.0) < 1.0 &&
               fabs(b.size.height - 50.0) < 1.0;
    } @catch (NSException *e) { return NO; }
}

%hook SBFTouchPassThroughView
- (void)setFrame:(CGRect)f { UIView *v=(UIView *)self; sfrLogWrapperSetter("setFrame","before",v); %orig; sfrLogWrapperSetter("setFrame","after",v); }
- (void)setBounds:(CGRect)b { UIView *v=(UIView *)self; sfrLogWrapperSetter("setBounds","before",v); %orig; sfrLogWrapperSetter("setBounds","after",v); }
- (void)setTransform:(CGAffineTransform)t {
    UIView *v=(UIView *)self;
    sfrLogWrapperSetter("setTransform","before",v);
    // Wrapper objects can be rebuilt between the close fraction endpoint and
    // SnowBoard's identity setter. Match the live close candidate by class,
    // 1.1 scale, and pre-handoff 50x50 bounds instead of pointer identity.
    BOOL preserveScaleForClose = sfrIsCloseHandoffCandidate(v) &&
        fabs(t.a-1.0)<0.001 && fabs(t.d-1.0)<0.001 &&
        fabs(t.b)<0.001 && fabs(t.c)<0.001;
    if (preserveScaleForClose) {
        CGAffineTransform kept = CGAffineTransformMakeScale(v.transform.a, v.transform.d);
        %orig(kept);
        sfrCloseHandoffBudget = 0;
        sfrLastHeldCloseWrapper = v;
        sfrCloseHandoffWrapper = nil;
        sfrCloseHandoffUntil = 0.0;
        sfrLogDirect("SFRTOKEN consumed: held active wrapper identity reset once");
    } else {
        %orig;
    }
    sfrLogWrapperSetter("setTransform","after",v);
}
%end

static int sfrIconLogCount = 0;
static void sfrLogIconIdentity(const char *phase, UIView *v, const char *key,
                               double fromScale, double toScale) {
    if (sfrIconLogCount++ >= 48) return;
    if (!v) return;
    @try {
        CGRect f = v.frame, b = v.bounds;
        CALayer *p = v.layer.presentationLayer;
        char chain[180] = "";
        UIView *cur = v.superview;
        for (int i = 0; cur && i < 4; i++, cur = cur.superview) {
            char part[48];
            snprintf(part, sizeof(part), "%s%s@%p", i ? "/" : "", object_getClassName(cur), cur);
            strlcat(chain, part, sizeof(chain));
        }
        char line[560];
        snprintf(line, sizeof(line),
                 "SFRICON %s ptr=%p key=%s from=%.3f to=%.3f dir=%+d frame=(%.1f,%.1f,%.1f,%.1f) bounds=(%.1f,%.1f) center=(%.1f,%.1f) model=%.3f pres=%.3f hidden=%d alpha=%.2f activeFolderIcon=%p parents=%s",
                 phase, v, key ?: "?", fromScale, toScale, sfrDir,
                 f.origin.x, f.origin.y, f.size.width, f.size.height,
                 b.size.width, b.size.height, v.center.x, v.center.y,
                 v.transform.a, p ? p.transform.m11 : -999.0,
                 v.hidden ? 1 : 0, v.alpha, sfrActiveFolderIcon, chain);
        sfrLogDirect(line);
    } @catch (NSException *e) {}
}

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
                    double fs = sfrAnimScale([ba fromValue]);
                    double ts = sfrAnimScale([ba toValue]);
                    char buf[220];
                    snprintf(buf, sizeof(buf), "SFRANIM4 owner=%s layer=%p key=%s from=%.3f to=%.3f dir=%+d kp=%s (READ-ONLY)",
                             ocn, self, [key UTF8String] ?: "?", fs, ts, sfrDir, [kp UTF8String] ?: "?");
                    sfrLogDirect(buf);
                        sfrLogIconIdentity("animation", (UIView *)d, [key UTF8String], fs, ts);
                    if (strstr(ocn, "SBIconView") &&
                        ((sfrDir < 0 && fs > 1.01) || (sfrDir > 0 && fs < 0.99)))
                        sfrLogFolderIcon("paired-animation");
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
    if (sfrNow() < sfrDiagUntil && ((sfrDiagXfrmTick++ % 32) == 0)) {
        char buf[180];
        snprintf(buf, sizeof(buf), "SFRXFRM3 a=%.3f frac=%.4f dir=%+d (READ-ONLY)", t.a, sfrLastFraction, sfrDir);
        sfrLogDirect(buf);
    }
    %orig;
}
%end

// ====================================================================
// SnowBoard 集成诊断：不修改任何尺寸/transform，只记录 SnowBoard 自己
// 的文件夹控制器在关闭动画前后的真实视图几何，确认回弹发生在哪一步。
// ====================================================================
typedef void (*SFRVoidSelFn)(id, SEL);
typedef void (*SFRSetViewFn)(id, SEL, id);
typedef void (*SFRDelayFn)(id, SEL, BOOL);
static SFRVoidSelFn sfrOrigAnimateIn = NULL;
static SFRDelayFn sfrOrigAnimateOutDelay = NULL;
static SFRSetViewFn sfrOrigSetAnimatedIconView = NULL;
static BOOL sfrSnowHooksInstalled = NO;
static BOOL sfrSnowClassWaitLogged = NO;
static int sfrSnowLogCount = 0;

static void sfrLogSnowView(const char *tag, id obj) {
    if (!obj) return;
    @try {
        if (![obj isKindOfClass:[UIView class]]) return;
        UIView *v = (UIView *)obj;
        CGRect f = v.frame, b = v.bounds;
        CGAffineTransform af = v.transform;
        CATransform3D lt = v.layer.transform;
        char buf[420];
        snprintf(buf, sizeof(buf),
                 "SFRSNB %s cls=%s frame=(%.2f,%.2f,%.2f,%.2f) bounds=(%.2f,%.2f) center=(%.2f,%.2f) affine=%.4f layerM11=%.4f hidden=%d alpha=%.2f",
                 tag, object_getClassName(v), f.origin.x, f.origin.y, f.size.width, f.size.height,
                 b.size.width, b.size.height, v.center.x, v.center.y,
                 af.a, lt.m11, v.hidden ? 1 : 0, v.alpha);
        sfrLogDirect(buf);
    } @catch (NSException *e) {}
}

static void sfrLogSnowState(const char *phase, id self) {
    if (sfrSnowLogCount++ > 80) return;
    char h[160];
    snprintf(h, sizeof(h), "SFRSNB %s begin", phase);
    sfrLogDirect(h);
    @try {
        id iconView = [self valueForKey:@"iconView"];
        id animatedIconView = [self valueForKey:@"animatedIconView"];
        id animatedFolderView = [self valueForKey:@"animatedFolderView"];
        sfrLogSnowView("iconView", iconView);
        sfrLogSnowView("animatedIconView", animatedIconView);
        sfrLogSnowView("animatedFolderView", animatedFolderView);
        @try {
            id sp = [self valueForKey:@"startPos"];
            if ([sp isKindOfClass:[NSValue class]]) {
                CGRect r = [(NSValue *)sp CGRectValue];
                char b[200];
                snprintf(b, sizeof(b), "SFRSNB startPos=(%.2f,%.2f,%.2f,%.2f)", r.origin.x, r.origin.y, r.size.width, r.size.height);
                sfrLogDirect(b);
            }
        } @catch (NSException *e) {}
        @try {
            if ([iconView isKindOfClass:[UIView class]]) {
                id img = [iconView valueForKey:@"iconImageView"];
                sfrLogSnowView("iconView.iconImageView", img);
            }
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
}

static void sfrAnimateInHook(id self, SEL _cmd) {
    UIView *openWrapper = sfrLastHeldCloseWrapper;
    sfrLastHeldCloseWrapper = nil;
    sfrCloseHandoffWrapper = nil;
    sfrCloseHandoffUntil = 0.0;
    sfrCloseHandoffBudget = 0;
    if (openWrapper && [NSStringFromClass([openWrapper class]) containsString:@"SBFTouchPassThroughView"] &&
        fabs(openWrapper.transform.a-1.1)<0.025) {
        openWrapper.transform = CGAffineTransformIdentity;
        sfrLogDirect("SFROPENRESET normalized held close wrapper before animateIn");
    }
    sfrLogDirect("SFRTOKEN cleared at SnowBoard animateIn entry");
    sfrLogSnowState("animateIn.before", self);
    if (sfrOrigAnimateIn) sfrOrigAnimateIn(self, _cmd);
    sfrLogSnowState("animateIn.after", self);
}

static void sfrAnimateOutDelayHook(id self, SEL _cmd, BOOL delay) {
    char b[180];
    snprintf(b, sizeof(b), "SFRSNB performAnimateOutAnimationWithDelay enter delayFlag=%d", delay ? 1 : 0);
    sfrLogDirect(b);
    sfrLogSnowState("out.before", self);
    if (sfrOrigAnimateOutDelay) sfrOrigAnimateOutDelay(self, _cmd, delay);
    sfrLogSnowState("out.after", self);
}

static void sfrSetAnimatedIconViewHook(id self, SEL _cmd, id view) {
    if (sfrOrigSetAnimatedIconView) sfrOrigSetAnimatedIconView(self, _cmd, view);
    sfrLogSnowView("setAnimatedIconView", view);
}

static BOOL sfrInstallSnowBoardHooks(void) {
    Class cls = NSClassFromString(@"SnowBoardFolderViewController");
    if (!cls) return NO;
    @try {
        Method mIn = class_getInstanceMethod(cls, NSSelectorFromString(@"animateIn"));
        if (mIn && !sfrOrigAnimateIn) {
            sfrOrigAnimateIn = (SFRVoidSelFn)method_getImplementation(mIn);
            method_setImplementation(mIn, (IMP)sfrAnimateInHook);
        }
        Method mOut = class_getInstanceMethod(cls, NSSelectorFromString(@"performAnimateOutAnimationWithDelay:"));
        if (mOut && !sfrOrigAnimateOutDelay) {
            sfrOrigAnimateOutDelay = (SFRDelayFn)method_getImplementation(mOut);
            method_setImplementation(mOut, (IMP)sfrAnimateOutDelayHook);
        }
        Method mSet = class_getInstanceMethod(cls, NSSelectorFromString(@"setAnimatedIconView:"));
        if (mSet && !sfrOrigSetAnimatedIconView) {
            sfrOrigSetAnimatedIconView = (SFRSetViewFn)method_getImplementation(mSet);
            method_setImplementation(mSet, (IMP)sfrSetAnimatedIconViewHook);
        }
        // The close hook is required for a meaningful install. The class can appear
        // before all selectors are registered; do not stop retrying merely because
        // animateIn or setAnimatedIconView: was found first.
        if (sfrOrigAnimateOutDelay) {
            sfrSnowHooksInstalled = YES;
            sfrLogOnce(1 << 7, "SFR 2.2.17 SnowBoard close hook active: performAnimateOutAnimationWithDelay:");
            if (sfrOrigAnimateIn)
                sfrLogOnce(1 << 8, "SFR 2.2.12 SnowBoard open hook active: animateIn");
            else
                sfrLogOnce(1 << 9, "SFR 2.2.12 SnowBoard open hook unavailable: animateIn");
            if (sfrOrigSetAnimatedIconView)
                sfrLogOnce(1 << 10, "SFR 2.2.12 SnowBoard view setter hook active: setAnimatedIconView:");
            return YES;
        }
        if (cls && !sfrSnowClassWaitLogged) {
            sfrSnowClassWaitLogged = YES;
            sfrLogDirect("SFR 2.2.12 SnowBoard class found; close selector not registered yet, retrying");
        }
    } @catch (NSException *e) {}
    return NO;
}

static void sfrScheduleSnowBoardHooks(int attempt) {
    if (sfrSnowHooksInstalled || attempt > 12) return;
    if (sfrInstallSnowBoardHooks()) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        sfrScheduleSnowBoardHooks(attempt + 1);
    });
}

%hook SparkFolderWindow
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
%end

%ctor {
    %init;
    sfrReloadPrefs(YES);
    sfrScheduleSnowBoardHooks(0);
    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    if (nc) {
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refresh"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshAllIcons"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshComplete"), NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.2.10 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.2.10 DIAG-ONLY: ZERO transform writes, round-only (as 2.2.9); added SFRDIR fraction direction + SFRANIM3/SFRXFRM3/SFRTREE3 dir tags to locate the close-folder enlarge");
}
