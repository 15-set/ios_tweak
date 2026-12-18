// SBFolderRound 2.1.0 —— 【纯诊断版】定位"调大图标后文件夹开合缩放"的真凶
//
// 【为什么要这个版本】
//   2.0.0 类级 hook SBIconView setTransform:，真机日志 setter=1593 / tree=789 —— hook
//   疯狂命中，画面却纹丝不动。这证明：动画期间屏幕上被缩放的视图，不是我改的 model
//   layer SBIconView，而是 CoreAnimation presentation layer / crossfade 快照。
//   前 7 版全部死在"补 model layer transform"这一个错误假设上。
//   本版不改任何尺寸逻辑（补偿全部撤掉），只记录决定性证据，一次锁定真凶。
//
// 【四个诊断点】
//   SFRANIM  : CALayer addAnimation:forKey: 里 key 含 transform 的动画，记录 delegate
//              类名 + from/to 的 scale(m11) —— 找出谁在做缩放动画、缩到多少。
//   SFRXFD   : SnowBoard 钩的 crossfade 方法 prepareToCrossfadeImageWithView:...，
//              记录 self/view 类名与 transform —— 看清 crossfade 传入谁。
//   SFRXFRM  : SBIconView setTransform: 每次写入的 a 值 + 类名 —— 谁在写 identity。
//   SFRTREE  : 文件夹树里类名含 Icon 的视图，同时记录 model.transform.a 与
//              presentationLayer.transform.m11 —— 【决定性】两者不同即证明屏幕走
//              presentation layer，改 model 永远无效。
//
// 【圆角基线】保留用户认可的 1.2.1 逐帧全树重写，不动。
// 铁律：纯 OC 方法 hook，零外部 tweak 依赖，只读 com.spark.snowboardprefs，
//       诊断日志严格限流，无 timer/轮询，weak + 有界，RootHide arm64e 自包含。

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

static double sfrNow(void) { return (double)CFAbsoluteTimeGetCurrent(); }

static double sfrAnimStart = -1000.0;
static BOOL sfrInAnimWindow(void) { return (sfrNow() - sfrAnimStart) < 2.0; }

// 诊断限流计数
static int sfrAnimTick = 0;
static int sfrXfrmTick = 0;
static int sfrTreeTick = 0;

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
        snprintf(msg, sizeof(msg), "SFR 2.1.0 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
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
// 诊断工具：取 NSValue 里 transform 的缩放分量 m11
// ====================================================================
static double sfrValM11(id val) {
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

static const char *sfrOwnerName(CALayer *layer) {
    @try {
        id del = [layer delegate];
        const char *cn = del ? object_getClassName(del) : object_getClassName(layer);
        return cn ?: "?";
    } @catch (NSException *e) { return "?"; }
}

// dump 文件夹树里类名含 Icon 的视图：【model vs presentation】决定性对比
static void sfrDumpIconTree(UIView *root) {
    if (!root) return;
    @try {
        NSMutableArray *q = [NSMutableArray arrayWithObject:root];
        int budget = 80, shown = 0;
        for (NSUInteger i = 0; i < q.count && budget-- > 0; i++) {
            UIView *v = [q objectAtIndex:i];
            if (![v isKindOfClass:[UIView class]]) continue;
            for (UIView *s in [v subviews])
                if ([s isKindOfClass:[UIView class]]) [q addObject:s];
            const char *cn = object_getClassName(v) ?: "";
            if (!strstr(cn, "Icon")) continue;
            double ma = v.transform.a;
            double pa = -999.0;
            CALayer *pl = [v.layer presentationLayer];
            if (pl) pa = pl.transform.m11;
            char buf[260];
            snprintf(buf, sizeof(buf), "SFRTREE cls=%s model=%.3f pres=%.3f", cn, ma, pa);
            sfrLogDirect(buf);
            if (++shown >= 14) break;
        }
    } @catch (NSException *e) {}
}

// ====================================================================
// 诊断 HOOKS
// ====================================================================

// ① transform 动画：谁在做缩放动画、from/to scale 多少
%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    @try {
        if (key && [key rangeOfString:@"transform"].location != NSNotFound) {
            if ((sfrAnimTick++ % 4) == 0) {
                double frm = -999.0, to = -999.0;
                if ([anim isKindOfClass:[CABasicAnimation class]]) {
                    frm = sfrValM11([(CABasicAnimation *)anim fromValue]);
                    to  = sfrValM11([(CABasicAnimation *)anim toValue]);
                } else if ([anim isKindOfClass:[CAKeyframeAnimation class]]) {
                    NSArray *vs = [(CAKeyframeAnimation *)anim values];
                    if (vs.count) { frm = sfrValM11([vs objectAtIndex:0]); to = sfrValM11([vs lastObject]); }
                }
                char buf[280];
                snprintf(buf, sizeof(buf), "SFRANIM owner=%s key=%s from=%.3f to=%.3f",
                         sfrOwnerName(self), [key UTF8String] ?: "?", frm, to);
                sfrLogDirect(buf);
            }
        }
    } @catch (NSException *e) {}
    %orig;
}
%end

// ② crossfade：SnowBoard 钩的核心方法，记录传入的视图
%hook SBIconImageView
- (void)prepareToCrossfadeImageWithView:(id)view crossfadeType:(int)type maskCorners:(BOOL)mc trueCrossfade:(BOOL)tc anchorPoint:(CGPoint)ap {
    @try {
        const char *vcn = view ? object_getClassName(view) : "nil";
        double va = -999.0, sa = -999.0;
        if ([view isKindOfClass:[UIView class]]) va = ((UIView *)view).transform.a;
        sa = ((UIView *)self).transform.a;
        char buf[280];
        snprintf(buf, sizeof(buf), "SFRXFD self=%s view=%s va=%.3f sa=%.3f",
                 object_getClassName(self) ?: "?", vcn, va, sa);
        sfrLogDirect(buf);
    } @catch (NSException *e) {}
    %orig;
}
%end

// ③ setTransform 写入：纯记录，不改参数
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t {
    @try {
        if ((sfrXfrmTick++ % 12) == 0) {
            char buf[220];
            snprintf(buf, sizeof(buf), "SFRXFRM cls=%s a=%.3f", object_getClassName(self) ?: "?", t.a);
            sfrLogDirect(buf);
        }
    } @catch (NSException *e) {}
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
    sfrAnimStart = sfrNow();
    %orig;
    sfrLogOnce(1 << 0, "SFR 2.1.0 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    // 诊断：dump model vs presentation
    if ((sfrTreeTick++ % 4) == 0) {
        UIView *fv = sfrActiveFolderView;
        if (fv) sfrDumpIconTree(fv);
        sfrDumpIconTree((UIView *)self);
    }
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    sfrAnimStart = sfrNow();
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) { sfrActiveFolderView = (UIView *)view; sfrApplyTree((UIView *)view); }
    sfrLogOnce(1 << 1, "SFR 2.1.0 active: prepareToCrossfadeWithFloatyFolderView hook hit");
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
    sfrAnimStart = sfrNow();
    %orig;
    sfrLogOnce(1 << 2, "SFR 2.1.0 active: zoom animator hook hit");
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 2.1.0 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR 2.1.0 DIAGNOSTIC build: log addAnimation/crossfade/model-vs-presentation");
}
