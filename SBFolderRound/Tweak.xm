// SBFolderRound 2.2.5 —— 根治"调大图标后文件夹开合 9 个图标先缩放再还原"
//   （2.2.5 修正 2.2.4 的锁目标方向反转：改为跟随系统传入的放大态）
// 【2.2.5 根因（SBFolderRound-5.log 决定性实证）】
//   2.2.4 的锚点锁【生效了但锁反了方向】：日志 SFRANCH 14 条全是
//   `in=1.040 base=1.000 -> 1.000`，SFRFIX `from=1.040 to=1.000 model=1.000 lock=1.000`。
//   即：系统传入的目标稳态是 1.040（图标调大到 1.05 后的正确大小），
//   但 2.2.4 把锚点采成 self.transform.a 的旧值 1.000（开窗瞬间动画未起），
//   于是每帧把系统想要的放大态按回 1.0；窗口结束锁失效→系统恢复 1.04。
//   "开合时缩到 1.0、关掉弹回 1.04" 正是用户看到的缩放再还原 —— 2.2.4 自己制造的。
// 【2.2.5 正解】
//   ① setTransform: 锚点取【系统传入的目标态 t.a】（放大态 1.04），不再取旧 self.transform.a；
//      若后续出现更大放大态（首帧记到旧值）则更新锚点；t.a≈1.0 的层记 1.0 不抬升。
//   ② CA addAnimation: 对 SBIconView 取动画两端中的放大态（max(from,to)，1.04）为 lock，
//      让 presentation 全程保持放大态，与窗口外一致；对快照/父层仍锁自身 model（1.0），
//      绝不抬升 —— 逐层判断，避开 2.0.0 用全局 1.05 把本该 1.0 的层抬高的坑。
//   ③ 结果：窗口内外图标都恒为放大态 1.04，无 1.0↔1.04 跳变 → 不再缩放。
//   ④ 保留 weak NSMapTable + 窗口过期清空 + 重入保护，无 timer/轮询（事件驱动）。
//   铁律不变：纯 OC hook、零外部依赖、只读 SnowBoard 域、RootHide arm64e 自包含。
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

// 2.2.4 核心：逐 SBIconView 的 model scale 锚点（weak key → NSNumber 稳态 scale）
static NSMapTable *sfrViewAnchors = nil;
static BOOL sfrSettingTransform = NO;   // 重入保护：%orig 内部再写 transform 不二次处理
static int sfrAnchTick = 0;

// 文件夹动画窗口：开合期间为 now+1.5s（2.2.3 从 0.7s 延长，覆盖 crossfade 快照层动画）
static double sfrFolderAnimUntil = 0.0;
static void sfrMarkFolderAnim(void) {
    double now = (double)CFAbsoluteTimeGetCurrent();
    // 2.2.4：新一次开合（上一窗口已过期）→ 清空上一轮的 setTransform 锚点，
    // 保证每个 view 在新窗口重新采样自身稳态，不跨轮污染。
    if (now > sfrFolderAnimUntil && sfrViewAnchors) {
        [sfrViewAnchors removeAllObjects];
    }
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
        snprintf(msg, sizeof(msg), "SFR 2.2.5 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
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
%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    // 快速前置判断：任何一步不满足立刻 %orig，窗口期外开销可忽略
    if (anim && key && sfrNow() < sfrFolderAnimUntil &&
        ([key isEqualToString:@"transform"] || [key isEqualToString:@"transform-2"])) {
        @try {
            id d = [self delegate];
            const char *ocn = d ? object_getClassName(d) : object_getClassName(self);
            // 2.2.3：去掉 2.2.2 的两处硬编码（class 精确 UIView + 写死 0.8/1.25）——
            //   SBFolderRound-3.log 实证：2.2.2 段 137 条 SFRFIX 全是 owner=SBIconView，
            //   快照层一条没抓到；0.8/1.25 只在旧诊断段出现。放大到 1.05 后系统补偿值变化，
            //   硬编码 pairA/pairB 全部失配 → 快照层放行 → 缩放回来。
            //   改为：owner 含 UIView 即视为候选快照层，用黑名单排除状态栏/开关器/电池/touch；
            //   只要动画前后 scale 有明显变化就锁该 layer 自身稳态，不写死任何数值。
            BOOL isIcon = (ocn && strstr(ocn, "SBIconView"));
            BOOL isSysUI = (ocn && (strstr(ocn, "UIStatusBar") || strstr(ocn, "_UIBattery") ||
                                    strstr(ocn, "SBFluidSwitcher") || strstr(ocn, "SBFTouchPassThrough") ||
                                    strstr(ocn, "ControlCenter")));
            BOOL isSnap = (ocn && strstr(ocn, "UIView") && !isSysUI && !isIcon);
            if (isIcon || isSnap) {
                NSString *kp = [(id)anim keyPath];
                if (kp && [kp rangeOfString:@"transform"].location != NSNotFound) {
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
                    // 快照层：scale 前后有明显变化才锁（不再写死补偿对数值）
                    BOOL proceed = YES;
                    if (isSnap) {
                        BOOL vFrom = (fromScale > 0.2 && fromScale < 10.0);
                        BOOL vTo = (toScale > 0.2 && toScale < 10.0);
                        proceed = (vFrom && vTo && fabs(fromScale - toScale) > 0.01);
                        // 放行时记限频日志，确认匹配逻辑；下次若仍缩放可据此判断漏网层
                        if (!proceed && ((sfrFixTick++ % 32) == 0)) {
                            char b2[200];
                            snprintf(b2, sizeof(b2), "SFRFIX skip owner=%s key=%s from=%.3f to=%.3f",
                                     ocn, [key UTF8String] ?: "?", fromScale, toScale);
                            sfrLogDirect(b2);
                        }
                    }
                    // ===== 2.2.1 关键修正（本次核心）=====
                    // 2.2.0 踩坑实证（SBFolderRound-1.log）：
                    //   key=transform   layer model=1.000  from=1.040 —— 2.2.0 用 from
                    //     兜底锁成 1.04，把稳态本就 1.0 的 view 抬到 1.04 → "开合放大一下"。
                    //   key=transform-2 layer model=1.040  from=0.962 —— 锁 1.04 本来就对。
                    // 正解：lock 恒等于"该 layer 动画前真实 model.m11"，绝不用动画 from 兜底；
                    //   也绝不能因 |m11-1| 很小而放行（放行 = 保留系统 1.04→1.0 缩放 = 没修）。
                    //   于是 model=1.0 的 view 锁 1.0→1.0、model=1.04 的锁 1.04→1.04：
                    //   每层 scale 全程恒定且等于自身稳态 —— 既不缩放，也不放大。
                    // 物理范围兜底：只有 model.m11 落在 (0.2, 10) 才介入，异常值不碰。
                    #define SFR_LOCK_VALID(x) ((x) > 0.2 && (x) < 10.0)
                    double modelM = [self transform].m11;
                    double lock = SFR_LOCK_VALID(modelM) ? modelM : -999.0;
                    // 2.2.5 核心修正：对 SBIconView，lock 目标取动画两端的【放大态】
                    //   （max(from,to)，日志里是 1.040），与 setTransform 锚点一致。
                    //   2.2.4 锁 model=1.000（开窗瞬间旧值）→ presentation 全程 1.0，
                    //   窗口结束系统恢复 1.04 → "缩放再还原"。本版让窗口内外都保持放大态。
                    //   逐层判断：动画两端没有放大态（hi<=1.005）的层仍用自身 model，
                    //   绝不抬升本就 1.0 的父层/快照层 —— 避开 2.0.0 全局放大坑。
                    if (isIcon && SFR_LOCK_VALID(fromScale) && SFR_LOCK_VALID(toScale)) {
                        double hi = (fromScale > toScale) ? fromScale : toScale;
                        if (hi > 1.005 && hi < 10.0) lock = hi;
                    }
                    if (proceed && SFR_LOCK_VALID(lock)) {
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
                            char buf[260];
                            snprintf(buf, sizeof(buf), "SFRFIX key=%s owner=%s from=%.3f to=%.3f model=%.3f lock=%.3f n=%d",
                                     [key UTF8String] ?: "?", ocn, fromScale, toScale, [self transform].m11, lock, sfrFixTick);
                            sfrLogDirect(buf);
                        }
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
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    if (!sfrSettingTransform && sfrNow() < sfrFolderAnimUntil &&
        t.a > 0.2 && t.a < 10.0) {
        @try {
            if (!sfrViewAnchors) sfrViewAnchors = [NSMapTable weakToStrongObjectsMapTable];
            NSNumber *anchor = [sfrViewAnchors objectForKey:self];
            if (!anchor) {
                // 2.2.5 核心修正（2.2.4 锁反方向的根因）：
                //   2.2.4 取 %orig 前的 self.transform.a 作锚点 = 开窗瞬间的旧值 1.000，
                //   而系统传入的 t.a=1.040 才是图标调大后的目标稳态。结果把 1.04 按回 1.0，
                //   窗口结束系统恢复 1.04 → 用户看到"缩放再还原"。
                //   2.2.5 改取传入的 t.a（系统目标态）为锚点：系统想要多大就锁多大。
                //   物理范围兜底已在入口 t.a∈(0.2,10) 做过。
                [sfrViewAnchors setObject:[NSNumber numberWithDouble:t.a] forKey:self];
                // 2.2.5 决定性诊断：首帧采到的锚点值（限频 32）——日志里应是 1.040 而非 1.000，
                // 直接判定"锚点方向是否改对"。2.2.4 的日志这里采的是旧值 1.000。
                if ((sfrAnchTick++ % 32) == 0) {
                    char buf[200];
                    snprintf(buf, sizeof(buf), "SFRANCH0 in=%.3f anchor=%.3f n=%d",
                             t.a, t.a, sfrAnchTick);
                    sfrLogDirect(buf);
                }
            } else {
                double base = [anchor doubleValue];
                // 2.2.5：若该 view 首帧采到的是旧值（如 1.0），后续系统给出更大放大态（1.04）
                // 则把锚点更新到放大态 —— 保证锚点跟随"系统最终想要的放大稳态"，不锁死在旧值。
                if (t.a > base + 0.01) {
                    base = t.a;
                    [sfrViewAnchors setObject:[NSNumber numberWithDouble:base] forKey:self];
                }
                if (fabs(t.a - base) > 0.002) {
                    // 逐帧拉回自身锚点，只改 scale(a/d)，保留位移(tx,ty)与旋转(b,c)
                    sfrSettingTransform = YES;
                    CGAffineTransform fixed = CGAffineTransformMake(base, t.b, t.c, base, t.tx, t.ty);
                    %orig(fixed);
                    sfrSettingTransform = NO;
                    if ((sfrAnchTick++ % 16) == 0) {
                        char buf[200];
                        snprintf(buf, sizeof(buf), "SFRANCH in=%.3f base=%.3f -> %.3f n=%d",
                                 t.a, base, base, sfrAnchTick);
                        sfrLogDirect(buf);
                    }
                    return;
                }
            }
        } @catch (NSException *e) {}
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
    sfrLogOnce(1 << 0, "SFR 2.2.5 active: setFloatyFolderCrossfadeFraction hook hit");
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
    sfrLogOnce(1 << 1, "SFR 2.2.5 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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
    sfrLogOnce(1 << 2, "SFR 2.2.5 active: zoom animator hook hit");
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.2.5 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.2.5 FIX: lock to system zoom-in scale (from t.a / anim max), not stale 1.0");
}
