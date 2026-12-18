// SBFolderRound 2.2.6 —— 根治"调大图标后文件夹开合 9 个图标缩放"
//   （2.2.6 停止在 SBIconView 上打转，转攻真正载体：transform.scale.x/y/xy 快照层动画）
// 【2.2.6 根因（SBFolderRound-6.log 决定性实证，六版首次锁对目标）】
//   ① 2.2.4 段 SFRTREE2 200 条全 model=1.000 pres=1.000 —— SBIconView 全程被锁死没缩放，
//      但用户仍看到缩放 => 缩放载体根本不是 SBIconView。前六版全锁错了对象。
//   ② 日志有 558 条 transform.scale.x/y/xy-<UUID> 动画，owner=UIView/
//      SBFTouchPassThroughView/CAShapeLayer/CATransformLayer —— iOS15 文件夹开合快照载体。
//      前六版 key 只精确匹配 transform/transform-2，这些全漏。
//   ③ 这些动画值是 NSNumber 标量，旧 sfrScaleOf 只认 NSValue → 返回 -999 →
//      被当成"无缩放"放行（日志满屏 from=-999 to=-999 即铁证）。
//   ④ 2.2.5 的 setTransform 放大态锚点 + CA max 双锁 → SFRANCH 在 1.0/1.04 横跳，
//      pres=1.082(=1.04²) 双重叠加，自己制造了"打开关闭都缩放一下"。
// 【2.2.6 正解】
//   ① 解析器 sfrScaleOf/sfrValueWithScale 补 NSNumber 支持 —— 终于读到快照层真实 scale。
//   ② CA hook key 从"精确 transform/transform-2"放宽到"任何含 transform 的 key"，
//      覆盖 scale.x/y/xy + UUID 后缀；owner 含 UIView/CALayer 系快照层（排系统 UI/圆角 mask）。
//   ③ lock 目标统一回"该层动画前自身 model 稳态"全程固定，绝不跟随放大态横跳 ——
//      消灭 2.2.5 的 1.082 双重叠加。
//   ④ SBIconView setTransform 降级为纯诊断不改值 —— 彻底不在 model 层制造横跳。
//   ⑤ 只碰 transform* 动画，圆角 mask.path/cornerRadius 一概放行 —— 背景圆角动画不受影响。
//   铁律不变：纯 OC hook、零外部依赖、只读 SnowBoard 域、RootHide arm64e 自包含、无 timer。
//
//   以下为历史链（存档）：
//   真凶链（三份真机日志实证）：
//     2.1.0 诊断：owner=SBIconView transform 1.040→1.000 / transform-2 0.962→1.000，
//                 SFRTREE model=1.040 pres=1.000 反复切 —— 缩放发生在 CA presentation layer。
//     2.2.1：每层锁自身 model 稳态（父 1.0 / 子 1.04）—— 放大消失，"好点了但仍缩放"。
//     2.2.2：试图补锁 owner 精确 UIView + 写死 0.8/1.25 的快照补偿对；SBFolderRound-3.log
//            实证 2.2.2 段 137 条 SFRFIX 全是 SBIconView，快照层一条没锁到 —— 图标从 1.0
//            调到 1.05 后系统补偿值改变，硬编码全部失配 → 行为退回 2.2.1。
//   2.2.3 正解：
//     ① owner 去掉 class 精确 UIView，改"含 UIView 且非系统 UI（状态栏/开关器/电池/touch）"；
//     ② 快照层不再写死 0.8/1.25，凡 scale 前后有明显变化即锁该层自身 model 稳态；
//     ③ 窗口期 0.7s→1.5s 覆盖快照层动画；
//     ④ 加 SFRTREE2 诊断（限频 0.05s）记录 model vs presentation —— 若 lock 生效，两者应相等；
//     ⑤ 加 SFRFIX skip 诊断（限频 32）记录被放行的 UIView 动画，下次日志可一次定位漏网层。
//   铁律：纯 OC 方法 hook，零外部 tweak 依赖，只读 com.spark.snowboardprefs，
//         窗口期外 addAnimation hook 只有两次廉价判断，无 timer/轮询，weak + 有界，
//         RootHide arm64e 自包含。圆角 1.2.1 逐帧基线不动。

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
#define SFR_KEY_ISIZE   @"CustomIconSize"
#define SFR_KEY_ISIZE_ON @"CustomIconSizeEnabled"
#define SFR_LOG_MAIN    @"/var/mobile/Library/Logs/SBFolderRound.log"
#define SFR_LOG_JB      @"/var/jb/var/mobile/Library/Logs/SBFolderRound.log"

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

static UIView *__weak sfrActiveFolderView = nil;
static UIView *__weak sfrActiveFolderIcon = nil;

static BOOL     sfrEnabled = NO;
static CGFloat  sfrCorner  = 13.0;
static double   sfrCachedScale = 1.0;
static double   sfrLastReloadTime = -1000.0;
static volatile BOOL sfrForceReload = NO;

// 2.2.6：model 层零干预 —— 已移除 2.2.4/2.2.5 的 weak 锚点表与重入标志。
static int sfrAnchTick = 0;   // 仅用于 SFRXFRM 诊断限频

// 文件夹动画窗口：开合期间为 now+1.5s（覆盖 crossfade 快照层动画）
static double sfrFolderAnimUntil = 0.0;
static void sfrMarkFolderAnim(void) {
    double now = (double)CFAbsoluteTimeGetCurrent();
    double until = now + 1.5;
    if (until > sfrFolderAnimUntil) sfrFolderAnimUntil = until;
}
// 2.2.3 决定性诊断：开窗期间每 0.05s 采样一次 Icon 视图的 model vs presentation scale
static double sfrDiagLast = 0.0;
static int sfrFixTick = 0;

static double sfrNow(void) { return (double)CFAbsoluteTimeGetCurrent(); }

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
        double s = 1.0;
        id so = sfrPrefValue(SFR_KEY_ISIZE_ON);
        if ([so isKindOfClass:[NSNumber class]] && [so boolValue]) {
            id sv = sfrPrefValue(SFR_KEY_ISIZE);
            s = [sv isKindOfClass:[NSNumber class]] ? [sv doubleValue] : 1.0;
            if (s < 0.5) s = 0.5; if (s > 1.5) s = 1.5;
        }
        sfrCachedScale = s;
        char msg[220];
        snprintf(msg, sizeof(msg), "SFR 2.2.6 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
                 sfrEnabled ? 1 : 0, sfrCorner, sfrCachedScale, [SFR_DOMAIN UTF8String]);
        sfrLogOnce(1 << 4, msg);
    } @catch (NSException *e) {}
}

static void sfrNotify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    sfrForceReload = YES;
    sfrReloadPrefs(YES);
}

// ---- 连续半径（圆角基线，不动）----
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
        // 2.2.3 决定性诊断：看锁定后 presentation 是否还偏离 model（限频 0.05s）
        double nd = sfrNow();
        if (nd < sfrFolderAnimUntil && (nd - sfrDiagLast) > 0.05) {
            sfrDiagLast = nd;
            int shown = 0;
            for (UIView *v in queue) {
                if (![v isKindOfClass:[UIView class]]) continue;
                const char *cn = object_getClassName(v) ?: "";
                if (!strstr(cn, "Icon")) continue;
                double ma = v.transform.a;
                CALayer *pl = [v.layer presentationLayer];
                double pa = pl ? pl.transform.m11 : -999.0;
                char db[200];
                snprintf(db, sizeof(db), "SFRTREE2 cls=%s model=%.3f pres=%.3f", cn, ma, pa);
                sfrLogDirect(db);
                if (++shown >= 10) break;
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
// 2.2.3 核心：CA transform 动画 scale 锁定工具
//   只改 scale 分量（CGAffineTransform.a/d 或 CATransform3D.m11/m22），
//   位移(tx,ty)/旋转(b,c)/透视分量原样保留 —— 只消灭缩放，不碰位移动画。
// ====================================================================
static double sfrScaleOf(id val) {
    if (!val) return -999.0;
    // 2.2.6 决定性修复：transform.scale.x/y/xy 的值是 NSNumber 标量，
    // 前五版只认 NSValue → 全部返回 -999 → 当成"无缩放"放行。这是六版无效的真正根因。
    if ([val isKindOfClass:[NSNumber class]]) return [(NSNumber *)val doubleValue];
    if (![val isKindOfClass:[NSValue class]]) return -999.0;
    const char *ct = [(NSValue *)val objCType];
    @try {
        if (strcmp(ct, @encode(CATransform3D)) == 0)
            return [(NSValue *)val CATransform3DValue].m11;
        if (strcmp(ct, @encode(CGAffineTransform)) == 0)
            return [(NSValue *)val CGAffineTransformValue].a;
    } @catch (NSException *e) {}
    return -999.0;
}

static id sfrValueWithScale(id val, double scale) {
    if (!val) return nil;
    // 2.2.6：NSNumber 标量原样类型返回（transform.scale.x/y/xy 需要 NSNumber）
    if ([val isKindOfClass:[NSNumber class]]) return [NSNumber numberWithDouble:scale];
    if (![val isKindOfClass:[NSValue class]]) return nil;
    const char *ct = [(NSValue *)val objCType];
    @try {
        if (strcmp(ct, @encode(CATransform3D)) == 0) {
            CATransform3D t = [(NSValue *)val CATransform3DValue];
            t.m11 = scale; t.m22 = scale;
            return [NSValue valueWithCATransform3D:t];
        }
        if (strcmp(ct, @encode(CGAffineTransform)) == 0) {
            CGAffineTransform t = [(NSValue *)val CGAffineTransformValue];
            t.a = scale; t.d = scale;
            return [NSValue valueWithCGAffineTransform:t];
        }
    } @catch (NSException *e) {}
    return nil;
}

// ====================================================================
// 2.2.3 核心 HOOK：在 CA 动画进入 layer 前把 scale 锁死
// ====================================================================
// 2.2.6 决定性重写：
//   【六版无效根因】SBFolderRound-6.log 硬证据：
//     ① 2.2.4 段 SFRTREE2 200 条全 model=1.000 pres=1.000 —— SBIconView 全程没缩放，
//        但用户仍看到缩放 => 缩放载体根本不是 SBIconView。
//     ② 日志有 558 条 transform.scale.x/y/xy-<UUID> 动画，owner=UIView/
//        SBFTouchPassThroughView/CAShapeLayer/CATransformLayer —— 这才是 iOS15 文件夹
//        开合的快照缩放载体。前六版 key 只精确匹配 transform/transform-2，全漏。
//     ③ 这些动画值是 NSNumber 标量，旧 sfrScaleOf 只认 NSValue → from/to=-999 →
//        "无缩放"放行（日志里满屏 from=-999 to=-999 就是解析失败铁证）。
//     ④ 2.2.5 的放大态 max(from,to)=1.04 + setTransform 锚点双锁 → pres=1.082(1.04²)，
//        自己制造了"打开关闭都缩放一下"。
//   【本版正解】
//     - key 匹配放宽到任何含 "transform" 的 key（覆盖 scale.x/y/xy + UUID 后缀）。
//     - 解析器 + 重写器补 NSNumber 支持。
//     - lock 目标统一回"该层动画前自身 model 稳态"，全程固定，绝不跟随放大态横跳。
//     - owner：SBIconView + 所有 UIView 系快照层（含 CATransformLayer/CAShapeLayer，
//       但排除状态栏/电池/开关器/圆角 mask），凡 scale 前后变化即锁。
//     - 只碰 transform* 动画，圆角(mask.path/cornerRadius)动画完全不碰，背景动画不受影响。
%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    // 快速前置判断：窗口期外只有两次廉价比较
    if (anim && key && sfrNow() < sfrFolderAnimUntil &&
        [(id)key rangeOfString:@"transform"].location != NSNotFound) {
        @try {
            NSString *kp = [(id)anim keyPath];
            // 只处理 transform 系动画；圆角 mask.path / cornerRadius 一律放行
            if (kp && [kp rangeOfString:@"transform"].location != NSNotFound) {
                id d = [self delegate];
                const char *ocn = d ? object_getClassName(d) : object_getClassName(self);
                // 系统 UI 黑名单：状态栏/电池/开关器/touch/控制中心 —— 不碰
                BOOL isSysUI = (ocn && (strstr(ocn, "UIStatusBar") || strstr(ocn, "_UIBattery") ||
                                        strstr(ocn, "SBFluidSwitcher") || strstr(ocn, "SBFTouchPassThrough") ||
                                        strstr(ocn, "ControlCenter")));
                if (!isSysUI) {
                    // 2.2.6：凡是 transform scale 动画都读数值（NSValue + NSNumber 双支持）
                    double fromScale = -999.0;
                    double toScale = -999.0;
                    if ([anim isKindOfClass:[CABasicAnimation class]]) {
                        CABasicAnimation *ba = (CABasicAnimation *)anim;
                        fromScale = sfrScaleOf([ba fromValue]);
                        toScale   = sfrScaleOf([ba toValue]);
                    } else if ([anim isKindOfClass:[CAKeyframeAnimation class]]) {
                        NSArray *vs = [(CAKeyframeAnimation *)anim values];
                        if (vs.count) {
                            fromScale = sfrScaleOf([vs objectAtIndex:0]);
                            toScale   = sfrScaleOf([vs lastObject]);
                        }
                    }
                    #define SFR_LOCK_VALID(x) ((x) > 0.2 && (x) < 10.0)
                    // 关键：lock = 该 layer 动画前的 model scale，全程固定。
                    // 对 CATransformLayer/UIView 快照层，model.m11 就是它的稳态 scale；
                    // 对 NSNumber 型 transform.scale.x/y，用当前 model.m11 单值回填。
                    double modelM = [self transform].m11;
                    double lock = SFR_LOCK_VALID(modelM) ? modelM : -999.0;
                    // 若 model 异常但动画两端有效且接近，取两端均值兜底（不取 max，避免放大）
                    if (!SFR_LOCK_VALID(lock) && SFR_LOCK_VALID(fromScale) && SFR_LOCK_VALID(toScale)) {
                        lock = (fromScale + toScale) * 0.5;
                    }
                    // 只要有 scale 变化（>0.005）就锁；NSNumber 型之前全被 -999 放行，现在能读到真值
                    BOOL changed = (SFR_LOCK_VALID(fromScale) && SFR_LOCK_VALID(toScale) &&
                                    fabs(fromScale - toScale) > 0.005);
                    if (changed && SFR_LOCK_VALID(lock)) {
                        BOOL did = NO;
                        if ([anim isKindOfClass:[CABasicAnimation class]]) {
                            CABasicAnimation *ba = (CABasicAnimation *)anim;
                            id nf = sfrValueWithScale([ba fromValue], lock);
                            id nt = sfrValueWithScale([ba toValue], lock);
                            if (nf) { [ba setFromValue:nf]; did = YES; }
                            if (nt) { [ba setToValue:nt]; did = YES; }
                        } else if ([anim isKindOfClass:[CAKeyframeAnimation class]]) {
                            CAKeyframeAnimation *ka = (CAKeyframeAnimation *)anim;
                            NSArray *vs = [ka values];
                            if (vs.count) {
                                NSMutableArray *nv = [NSMutableArray arrayWithCapacity:vs.count];
                                for (id v in vs) {
                                    id x = sfrValueWithScale(v, lock);
                                    [nv addObject:(x ?: v)];
                                }
                                [ka setValues:nv]; did = YES;
                            }
                        }
                        if (did && ((sfrFixTick++ % 8) == 0)) {
                            char buf[280];
                            snprintf(buf, sizeof(buf), "SFRFIX key=%s owner=%s from=%.3f to=%.3f model=%.3f lock=%.3f n=%d",
                                     [key UTF8String] ?: "?", ocn ?: "?", fromScale, toScale, modelM, lock, sfrFixTick);
                            sfrLogDirect(buf);
                        }
                    } else if ((sfrFixTick % 16) == 0) {
                        // 放行诊断：记录含 transform 但被跳过的动画（便于一次判死）
                        char b2[240];
                        snprintf(b2, sizeof(b2), "SFRFIX skip owner=%s key=%s from=%.3f to=%.3f model=%.3f",
                                 ocn ?: "?", [key UTF8String] ?: "?", fromScale, toScale, modelM);
                        sfrLogDirect(b2);
                    }
                }
            }
        } @catch (NSException *e) {}
    }
    %orig;
}
%end

// ====================================================================
// 2.2.4 核心 HOOK：SBIconView model 层 setTransform: 逐 view 锚点锁
//   日志实证：缩放在 2.2.3 后已不在 presentation（21/21 model==pres），
//   而在 SBIconView 自身 model transform 被逐帧写成 1.0/1.04 离散值。
//   正解：每个 view 进窗口第一次写 transform 时记下它的稳态 a 作锚点，
//   之后每帧把 scale 拉回该锚点（各锁各的，不用全局值），位移/旋转原样保留。
//   这样窗口内 model 全程恒定 → 2.2.3 的 CA 锁把 presentation 也锁成同一值 → 双重恒定。
// ====================================================================
// 2.2.6：SBIconView setTransform 从"锚点强锁"降级为"纯诊断、不改值"。
//   理由：SBFolderRound-6.log 证明 2.2.4 已把 SBIconView model/pres 全锁成 1.000 仍无效，
//   而 2.2.5 的放大态锚点 + CA max 双锁造成 pres=1.082 双重叠加（自造缩放）。
//   故本版彻底不在 model 层动 SBIconView，全部交给 CA hook 统一锁 transform.scale 载体。
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    if (sfrNow() < sfrFolderAnimUntil && t.a > 0.2 && t.a < 10.0 &&
        ((sfrAnchTick++ % 32) == 0)) {
        char buf[200];
        snprintf(buf, sizeof(buf), "SFRXFRM cls=SBIconView a=%.3f", t.a);
        sfrLogDirect(buf);
    }
    %orig;
}
%end

// 圆角基线 hooks（不动）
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
    sfrMarkFolderAnim();
    %orig;
    sfrLogOnce(1 << 0, "SFR 2.2.6 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    sfrMarkFolderAnim();
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) { sfrActiveFolderView = (UIView *)view; sfrApplyTree((UIView *)view); }
    sfrLogOnce(1 << 1, "SFR 2.2.6 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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

%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    sfrMarkFolderAnim();
    %orig;
    sfrLogOnce(1 << 2, "SFR 2.2.6 active: zoom animator hook hit");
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.2.6 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.2.6 FIX: lock NSNumber scale.x/y/xy snapshot layers + NSValue parser, no model-layer jump");
}
