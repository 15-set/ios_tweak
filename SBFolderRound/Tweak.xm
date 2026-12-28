// king23: close match; no per-frame diagnostics.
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
static CGFloat k27Size=1.0;
static unsigned k27Refresh;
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

@protocol K29ReadOnlyPrefs
+ (id)getPrefForKey:(NSString *)key;
@end
static Class<K29ReadOnlyPrefs> k29Reader(void) {
    Class c=NSClassFromString(@"SnowBoardPreferencesManager");
    Method m=class_getClassMethod(c,@selector(getPrefForKey:));
    char type[8]={0};
    if (!m || method_getNumberOfArguments(m)!=3) return Nil;
    method_getReturnType(m,type,sizeof(type));
    if(type[0]!='@') return Nil;
    method_getArgumentType(m,2,type,sizeof(type));
    return type[0]=='@' ? (Class<K29ReadOnlyPrefs>)c : Nil;
}
static unsigned k29Sources;
static id sfrPrefValue(NSString *key) {
    @try {
        id n=[k29Reader() getPrefForKey:key];
        if ([n isKindOfClass:NSNumber.class]) { k29Sources|=1; return n; }
    } @catch(NSException *e) {}
    id cf=CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,(__bridge CFStringRef)SFR_DOMAIN));
    if ([cf isKindOfClass:NSNumber.class]) { k29Sources|=2; return cf; }
    k29Sources|=4;
    return sfrPrefFromFiles(key);
}
static void sfrReloadPrefs(BOOL force) {
    double now = sfrNow();
    if (!force && !sfrForceReload && (now - sfrLastReloadTime) < 0.25) return;
    sfrLastReloadTime = now;
    sfrForceReload = NO;
    @try {
        k29Sources=0;
        id ev = sfrPrefValue(SFR_KEY_ENABLE);
        BOOL enableOn = [ev isKindOfClass:[NSNumber class]] ? [ev boolValue] : NO;
        id fv = sfrPrefValue(SFR_KEY_FORCE);
        if ([fv isKindOfClass:[NSNumber class]] && [fv boolValue]) enableOn = YES;
        sfrEnabled = enableOn;

        id rv = sfrPrefValue(SFR_KEY_RADIUS);
        CGFloat r = [rv isKindOfClass:[NSNumber class]] ? [rv doubleValue] : 13.0;
        if (r < 0) r = 0;
        if (r > 30) r = 30;
        if (!isfinite(r)) r=13;
        BOOL custom=[sfrPrefValue(@"CustomIconSizeEnabled") boolValue];
        CGFloat scale=custom ? [sfrPrefValue(@"CustomIconSize") doubleValue] : 1;
        if (!isfinite(scale) || scale<.299 || scale>1.501) scale=1;
        sfrCorner = r;
        k27Size=scale;
        static NSString *last=nil;
        NSString *msg27=[NSString stringWithFormat:@"SFR29 prefs sources=%u enabled=%d corner=%.2f custom=%d size=%.3f",k29Sources,sfrEnabled,r,custom,scale];
        if (![last isEqualToString:msg27]) { last=msg27; sfrLogDirect(msg27.UTF8String); }
        char msg[200];
        snprintf(msg, sizeof(msg), "SFR 2.2.10 PREFS enabled=%d corner=%.1f (domain=%s)",
                 sfrEnabled ? 1 : 0, sfrCorner, [SFR_DOMAIN UTF8String]);
        sfrLogOnce(1 << 4, msg);
    } @catch (NSException *e) {}
}

// SnowBoard 设置刷新通知 —— 只监听，不发、不写别家 plist。
static void sfrNotify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        unsigned ticket=++k27Refresh;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,120*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
            if (ticket==k27Refresh) sfrReloadPrefs(YES);
        });
    });
}

// ---- 连续半径：短边 60→288pt 单调线性插值，全程无阶跃、无回落 ----
static CGFloat sfrRadiusForBounds(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    CGFloat rSmall = sfrCorner;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 60.0 * 0.5) rSmall = 60.0 * 0.5;
    CGFloat rLarge = sfrCorner * 2.9;
    if (rLarge < 0) rLarge = 0;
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
        if (!isfinite(rad) || rad < 0) return;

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
                // Explicit zero clears a previous rounded mask.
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
    if (!sfrEnabled || !root || ![root isKindOfClass:[UIView class]]) return;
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

#include "K23Match.h"
#include "K26Mini.h"
#include "K27Radius.h"

%hook SBFTouchPassThroughView
- (void)didMoveToWindow {
    %orig;
    if (k26Targets && !((UIView *)self).window && [k26Targets containsObject:(UIView *)self]) {
        [((UIView *)self).layer removeAnimationForKey:k26Key];
        [k26Targets removeObject:(UIView *)self];
    }
    if ((UIView *)self==sfrMatchedWrapper && !((UIView *)self).window) sfrClearMatch();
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
- (void)didMoveToWindow {
    %orig;
    if ((UIView *)self==sfrMatchedWrapper && !((UIView *)self).window) sfrClearMatch();
}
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
    if (![NSThread isMainThread]) { %orig; return; }
    if(fraction==0 || fraction==1) sfrReloadPrefs(YES); else sfrReloadPrefs(NO);
    UIView *icon=sfrActiveFolderIcon;
    unsigned ev=++k25epoch;
    BOOL trace=fraction==0.0 && k25count<4;
    double t=CACurrentMediaTime();
    if(trace) {
        ++k25count;
        k25Frame(ev,-1,t,sfrActiveFolderView,icon,nil,alreadyAnimating);
    }
    k26Clear();
    sfrClearMatch();
    %orig;
    if (fraction==0.0 && delay==0.0 && icon && icon==sfrActiveFolderIcon) {
        @try { sfrCloseMatch(icon,alreadyAnimating); } @catch (NSException *e) {}
    }
    CGFloat k29Measured=0;
    if (fraction==0.0 && ev==k25epoch) {
        @try { k26Close(sfrActiveFolderIcon ?: icon,ev,&k29Measured); }
        @catch (NSException *e) { k26Clear(); sfrLogOnce(1<<11,"SFR26 close error"); }
    }
    if (ev==k25epoch && (fraction==0 || fraction==1)) {
        @try { k27Start(sfrActiveFolderIcon ?: icon,ev,fraction==0,k29Measured); }
        @catch(NSException *e) { sfrLogOnce(1<<12,"SFR27 start error"); }
    }
    if(trace && ev==k25epoch) k25Follow(ev,t,alreadyAnimating,sfrActiveFolderIcon ?: icon);
    if (sfrActiveFolderView) sfrApplyTree(sfrActiveFolderView);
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
            CFSTR("com.spark.snowboard.refreshNow"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refresh"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshAllIcons"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, sfrNotify,
            CFSTR("com.spark.snowboard.refreshComplete"), NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
    sfrLogDirect("SFR KING29 START unique=sync");
}
