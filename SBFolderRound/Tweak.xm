// SBFolderRound king19 — bounded read-only display-link handoff and grid diagnostics.
// King18 fixes multiline snapshot logging so every view record is persisted. No animation writes.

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
            if (!f) continue;
            const char *start = msg ?: "";
            const char *p = start;
            while (*p) {
                const char *nl = strchr(p, '\n');
                size_t len = nl ? (size_t)(nl - p) : strlen(p);
                if (len) fwrite(p, 1, len, f);
                fputc('\n', f);
                if (!nl) break;
                p = nl + 1;
            }
            fclose(f);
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

// king19: short-lived display-link sampler. Values are buffered on main and flushed once off-main.
#include "K19Sampler.xm"

// king21: read-only hooks for the model-matched desktop folder host.
%hook SBIconView
- (void)setTransform:(CGAffineTransform)t { %orig; sfrK21LogHostSetter((UIView *)self,"setTransform",((UIView *)self).bounds,t); }
- (void)setBounds:(CGRect)b { %orig; sfrK21LogHostSetter((UIView *)self,"setBounds",b,((UIView *)self).transform); }
- (void)setFrame:(CGRect)f { %orig; sfrK21LogHostSetter((UIView *)self,"setFrame",f,((UIView *)self).transform); }
- (void)setCenter:(CGPoint)p { %orig; sfrK21LogHostSetter((UIView *)self,"setCenter",((UIView *)self).bounds,((UIView *)self).transform); }
%end


%hook SBFTouchPassThroughView
- (void)setBounds:(CGRect)b { %orig; sfrK19Setter((UIView *)self,"setBounds",b,((UIView *)self).transform); }
- (void)setTransform:(CGAffineTransform)t { %orig; sfrK19Setter((UIView *)self,"setTransform",((UIView *)self).bounds,t); }
%end

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)cfg {
    id inst = %orig;
    if (inst) sfrActiveFolderView = (UIView *)inst;
    return inst;
}
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; sfrK19Setter((UIView *)self,"setBounds",bounds,((UIView *)self).transform); sfrApplyTree((UIView *)self); }
- (void)setFrame:(CGRect)frame { %orig; sfrApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; sfrApplyTree((UIView *)self); }
%end

%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    sfrLogOnce(1 << 0, "SFR 2.2.10 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) sfrApplyTree(bg);
    UIView *fv = sfrActiveFolderView;
    if (fv) sfrApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) { sfrActiveFolderView = (UIView *)view; sfrApplyTree((UIView *)view); }
    sfrLogOnce(1 << 1, "SFR 2.2.10 active: prepareToCrossfadeWithFloatyFolderView hook hit");
}
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; sfrApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; sfrK19Setter((UIView *)self,"setBounds",bounds,((UIView *)self).transform); sfrApplyTree((UIView *)self); }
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
    sfrK19Setter((UIView *)self,"setBounds",bounds,((UIView *)self).transform);
    UIView *me = (UIView *)self;
    if (sfrIsInsideFolder(me)) @try { sfrRoundOneLayer(me.layer, bounds); } @catch (NSException *e) {}
}
%end


// 缩放动画驱动点（只读诊断）：记录原生补偿动画的 from/to，绝不修改。
// king18: bounded read-only snapshots, target fraction is NOT measured progress.
// All view reads and event numbering are main-thread only. No display link/timer.
static unsigned int sfrKing17Events = 0;
static NSString *sfrKing17Transform(CATransform3D t) {
    return [NSString stringWithFormat:@"[%.9g,%.9g,%.9g,%.9g;%.9g,%.9g,%.9g,%.9g;%.9g,%.9g,%.9g,%.9g;%.9g,%.9g,%.9g,%.9g]",
        t.m11,t.m12,t.m13,t.m14,t.m21,t.m22,t.m23,t.m24,
        t.m31,t.m32,t.m33,t.m34,t.m41,t.m42,t.m43,t.m44];
}
static void sfrKing17AppendView(NSMutableString *out, NSString *role, UIView *v) {
    if (!v) { [out appendFormat:@"\n %@ nil", role]; return; }
    CGAffineTransform a = v.transform;
    CALayer *l = v.layer;
    CALayer *p = (CALayer *)l.presentationLayer;
    [out appendFormat:@"\n %@ %@<%p> parent=%@<%p> layer=%p frame=%@ bounds=%@ center=%@ affine=[%.9g,%.9g,%.9g,%.9g,%.9g,%.9g] modelT=%@ modelBounds=%@ modelPosition=%@ animationKeys=%@ presentation=%p",
        role, NSStringFromClass(v.class), (void *)v,
        v.superview ? NSStringFromClass(v.superview.class) : @"nil", (void *)v.superview,
        (void *)l, NSStringFromCGRect(v.frame), NSStringFromCGRect(v.bounds), NSStringFromCGPoint(v.center),
        a.a,a.b,a.c,a.d,a.tx,a.ty,sfrKing17Transform(l.transform),
        NSStringFromCGRect(l.bounds),NSStringFromCGPoint(l.position),l.animationKeys ?: @[],(void *)p];
    if (p) [out appendFormat:@" presentationT=%@ presentationBounds=%@ presentationPosition=%@ presentationKeys=%@",
        sfrKing17Transform(p.transform),NSStringFromCGRect(p.bounds),NSStringFromCGPoint(p.position),p.animationKeys ?: @[]];
}
static void sfrKing17Snapshot(unsigned int event, const char *phase, uintptr_t animatorID,
                              double target, BOOL already, double delay,
                              UIView *entryIcon, UIView *entryWrapper) {
    if (![NSThread isMainThread]) return;
    @try {
        NSMutableString *out = [NSMutableString stringWithFormat:
            @"SFRKING19 event=%u phase=%s time=%.9f animator=0x%llx targetFraction=%.9g alreadyAnimating=%d delay=%.9g activeIcon=%p entryIcon=%p entryWrapper=%p READ_ONLY targetIsNotProgress=1",
            event,phase,CACurrentMediaTime(),(unsigned long long)animatorID,target,already?1:0,delay,
            (void *)sfrActiveFolderIcon,(void *)entryIcon,(void *)entryWrapper];
        sfrKing17AppendView(out,@"entryIcon",entryIcon);
        sfrKing17AppendView(out,@"entryWrapper",entryWrapper);
        UIView *v = entryWrapper.superview;
        for (int i=0; v && i<6; i++,v=v.superview)
            sfrKing17AppendView(out,[NSString stringWithFormat:@"parent[%d]",i],v);
        if (sfrActiveFolderIcon != entryIcon) {
            sfrKing17AppendView(out,@"currentActiveIcon",sfrActiveFolderIcon);
            sfrKing17AppendView(out,@"currentActiveWrapper",sfrActiveFolderIcon.superview);
        }
        sfrLogDirect(out.UTF8String); // One bounded write batch per phase, not per frame.
    } @catch (NSException *e) {}
}

%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    UIView *entryIcon = sfrActiveFolderIcon;
    __weak UIView *weakIcon = entryIcon;
    __weak UIView *weakWrapper = entryIcon.superview;
    unsigned int event = 0;
    BOOL record = NO;
    if ([NSThread isMainThread] && sfrKing17Events < 48) { event = ++sfrKing17Events; record = YES; }
    if (record) sfrKing17Snapshot(event, "entry", (uintptr_t)self, fraction, alreadyAnimating, delay, entryIcon, weakWrapper);
    @try { %orig; }
    @finally {
        if (record) {
            sfrKing17Snapshot(event, "exit", (uintptr_t)self, fraction, alreadyAnimating, delay, weakIcon, weakWrapper);
            __weak id weakAnimator = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.0167 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    id animator = weakAnimator; UIView *icon = weakIcon; UIView *wrapper = weakWrapper;
                    if (animator) sfrKing17Snapshot(event, "next-main-queue-frame", (uintptr_t)animator, fraction, alreadyAnimating, delay, icon, wrapper);
                });
            });
            sfrK19Start(event,self,weakIcon,weakWrapper,fraction == 0.0);
        }
    }
    sfrLogOnce(1 << 2, "SFR KING19 diagnostic hook active; read-only display-link sampler");
    if (sfrActiveFolderView) sfrApplyTree((UIView *)sfrActiveFolderView);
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
                sfrLogOnce(1 << 8, "SFR KING19 SnowBoard open hook active: animateIn");
            else
                sfrLogOnce(1 << 9, "SFR KING19 SnowBoard open hook unavailable: animateIn");
            if (sfrOrigSetAnimatedIconView)
                sfrLogOnce(1 << 10, "SFR KING19 SnowBoard view setter hook active: setAnimatedIconView:");
            return YES;
        }
        if (cls && !sfrSnowClassWaitLogged) {
            sfrSnowClassWaitLogged = YES;
            sfrLogDirect("SFR KING19 SnowBoard class found; close selector not registered yet, retrying");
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
    sfrLogDirect("SFR KING22 START unique=king22-ancestor closeMaxDurationMs=1800 modelMatchedHosts=ancestor-chain-window-scene setters=read-only");
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound KING19 loaded into SpringBoard");
    sfrLogOnce(1 << 6, "SFR KING19 read-only bounded CADisplayLink geometry, animation-key, setter and folder-grid samples");
}
