// SBFolderRound 2.2.7 —— 根治"调图标大小后文件夹开合图标缩放"
// 【八版失败根因（SBFolderRound-7.log 铁证，与用户现象完全一致）】
//   - 用户把图标调到 1.05（PREFS scale=1.050），开关文件夹时 9 个图标 transform
//     整体在 1.000 <-> 1.040 跳：SFRTREE2 model=1.000 x318 / model=1.040 x238；
//     SFRXFRM 逐帧写 a=1.040 / a=1.000。1.040≈1/0.962 正是图标放大 1.05 带来的
//     额外 scale —— 这就解释了"调大→开关放大、调小→开关缩小"。
//   - 2.2.4 只锁 SBIconView 的 model(1.000)，漏了快照层 transform.scale.x/y/xy → 无效。
//   - 2.2.6 只锁 CA 动画但 lock 取会跳变的 model.m11(1.0/1.04)，两条轨道锁到不同值
//     （transform 锁 1.000、transform-2 锁 1.040）→ 仍跳；且快照层增量动画被 changed 判据 skip。
// 【2.2.7 正解】不再读取任何会跳变的 model 值，统一钉死 identity(1.000)：
//   ① setTransform: 窗口期内强制 scale(a,d)=1.000，保留位移(tx,ty)/旋转(b,c)，重入保护。
//   ② addAnimation: 窗口期内所有 transform 系动画（含 scale.x/y/xy+UUID、byValue、
//      keyframe values）的 scale 分量无条件置 1.000，保留 translation，不再判断 changed。
//   ③ 圆角 mask.path/cornerRadius 一律不碰，背景圆角动画不受影响。
//   ④ 纯事件驱动、无 timer、weak 引用、只读 SnowBoard 域、RootHide arm64e 自包含。
//
//   历史链（存档）：2.2.0~2.2.6 均围绕"锁哪一层/锁什么值"打转，详见备份 .bak-pre*。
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
        snprintf(msg, sizeof(msg), "SFR 2.2.7 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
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
// ====================================================================
// 2.2.7 核心：把文件夹开合期间所有 transform 缩放统一钉死为 identity(1.000)
// ====================================================================
static BOOL sfrSettingTransform = NO;   // 重入保护：%orig 内部再写 transform 不二次处理

// 把动画值里的 scale 分量改成 1.000，保留位移/旋转；非 scale 类型返回 nil 表示不碰。
static id sfrIdentityOf(id val, NSString *kp) {
    if (!val) return nil;
    BOOL isScaleKey = (kp && [kp rangeOfString:@"scale"].location != NSNotFound);
    if ([val isKindOfClass:[NSNumber class]]) {
        // transform.scale.x/y/xy 的单值（含 byValue 增量）；其他 NSNumber 不碰
        return isScaleKey ? [NSNumber numberWithDouble:1.0] : nil;
    }
    if (![val isKindOfClass:[NSValue class]]) return nil;
    const char *ct = [(NSValue *)val objCType];
    @try {
        if (strcmp(ct, @encode(CATransform3D)) == 0) {
            CATransform3D m = [(NSValue *)val CATransform3DValue];
            m.m11 = 1.0; m.m22 = 1.0;              // 保留 m41/m42 位移、m33
            return [NSValue valueWithCATransform3D:m];
        }
        if (strcmp(ct, @encode(CGAffineTransform)) == 0) {
            CGAffineTransform m = [(NSValue *)val CGAffineTransformValue];
            m.a = 1.0; m.d = 1.0;                  // 保留 tx/ty 位移
            return [NSValue valueWithCGAffineTransform:m];
        }
    } @catch (NSException *e) {}
    return nil;
}

%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    // 窗口期外只有两次廉价比较
    if (anim && key && sfrNow() < sfrFolderAnimUntil) {
        @try {
            NSString *kp = [(id)anim keyPath];
            // 只碰 transform 系动画；圆角 mask.path/cornerRadius 一概放行
            if (kp && [kp rangeOfString:@"transform"].location != NSNotFound) {
                id d = [self delegate];
                const char *ocn = d ? object_getClassName(d) : object_getClassName(self);
                BOOL isSysUI = (ocn && (strstr(ocn, "UIStatusBar") || strstr(ocn, "_UIBattery") ||
                                        strstr(ocn, "SBFluidSwitcher") || strstr(ocn, "SBFTouchPassThrough") ||
                                        strstr(ocn, "ControlCenter")));
                if (!isSysUI) {
                    BOOL did = NO;
                    if ([anim isKindOfClass:[CABasicAnimation class]]) {
                        CABasicAnimation *ba = (CABasicAnimation *)anim;
                        id v;
                        if ((v = [ba fromValue])) { id n = sfrIdentityOf(v, kp); if (n) { [ba setFromValue:n]; did = YES; } }
                        if ((v = [ba toValue]))   { id n = sfrIdentityOf(v, kp); if (n) { [ba setToValue:n]; did = YES; } }
                        if ((v = [ba byValue]))   { id n = sfrIdentityOf(v, kp); if (n) { [ba setByValue:n]; did = YES; } }
                    } else if ([anim isKindOfClass:[CAKeyframeAnimation class]]) {
                        CAKeyframeAnimation *ka = (CAKeyframeAnimation *)anim;
                        NSArray *vs = [ka values];
                        if (vs.count) {
                            NSMutableArray *nv = [NSMutableArray arrayWithCapacity:vs.count];
                            for (id v in vs) { id x = sfrIdentityOf(v, kp); [nv addObject:(x ?: v)]; }
                            [ka setValues:nv]; did = YES;
                        }
                    }
                    if (did && ((sfrFixTick++ % 16) == 0)) {
                        char buf[220];
                        snprintf(buf, sizeof(buf), "SFRFIX2 owner=%s key=%s -> identity",
                                 ocn ?: "?", [key UTF8String] ?: "?");
                        sfrLogDirect(buf);
                    }
                }
            }
        } @catch (NSException *e) {}
    }
    %orig;
}
%end

// 2.2.7：SBIconView model 层也钉死 identity —— 防止动画结束后 presentation 回落到跳变 model。
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    if (!sfrSettingTransform && sfrNow() < sfrFolderAnimUntil && t.a > 0.2 && t.a < 10.0) {
        @try {
            if (fabs(t.a - 1.0) > 0.002 || fabs(t.d - 1.0) > 0.002) {
                CGAffineTransform fixed = CGAffineTransformMake(1.0, t.b, t.c, 1.0, t.tx, t.ty);
                if ((sfrAnchTick++ % 32) == 0) {
                    char buf[200];
                    snprintf(buf, sizeof(buf), "SFRXFRM2 in=%.3f -> 1.000", t.a);
                    sfrLogDirect(buf);
                }
                sfrSettingTransform = YES;
                %orig(fixed);
                sfrSettingTransform = NO;
                return;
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
    sfrLogOnce(1 << 0, "SFR 2.2.7 active: setFloatyFolderCrossfadeFraction hook hit");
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
    sfrLogOnce(1 << 1, "SFR 2.2.7 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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
    sfrLogOnce(1 << 2, "SFR 2.2.7 active: zoom animator hook hit");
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.2.7 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.2.7 FIX: pin all transform scale to identity 1.000 (model + CA + byValue + keyframe) during folder animation");
}
