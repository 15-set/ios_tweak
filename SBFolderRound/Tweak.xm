// SBFolderRound 1.1.0 —— SnowBoard 文件夹背景「圆角动画连续跟随」修复
//
// 1.1.0 性能重构（修 1.0.0 开合动画卡顿）：
//   1.0.0 在动画每一帧做 6~8 次整棵 view 树遍历 + O(n²) 队列头删 + 每节点重建 CGPath，
//   16.7ms 帧预算根本跑不完 → 肉眼可见顿挫。
//   1.1.0 拆成 cold/hot 两条路径：
//     · cold（文件夹创建 / crossfade 准备 / layout）：全树遍历一次，把符合白名单的
//       背景 layer 收进 weak 有界集合 sfrTracked（<=32）。用索引游标 BFS，无 O(n²)。
//     · hot（zoom animator 逐帧 / crossfade fraction 逐帧 / setBounds/setFrame/setCornerRadius）：
//       只遍历 sfrTracked 里的少数 layer，按当前 bounds 重算圆角。圆角主体走 GPU 属性
//       cornerRadius + cornerCurve=continuous（每帧改极便宜）；mask.path 仅在尺寸/半径
//       真变化时才重建，且用关联对象缓存做幂等跳过。
//     · sfrInWork 重入标志防止 setCornerRadius → hook → 更新 → setCornerRadius 递归。
//
// 只做一件事：文件夹打开/关闭动画过程中，背景圆角连续跟随 SnowBoard 的圆角设置，
// 圆↔方无跳变、无卡顿。绝不改 App 图标 / 九宫格 / 角标 / widget / 图标大小。
//
// 圆角真相源：SnowBoard 自己的设置 com.spark.snowboardprefs
//       CustomCornerRadiusEnabled（开关）+ CustomCornerRadius（滑块 0~30，默认 13）。
//       CFPreferencesCopyAppValue + 真实 plist 文件回退（清缓存后仍可用）。
//       设置变更时 SnowBoard 发 com.spark.snowboard.* 通知，本 tweak 只【监听】不发。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
//       零外部 tweak 依赖，不写别家 plist、不发别家通知；纯事件驱动无 timer 无轮询；
//       不自动 respring；无显式锁、缓存 weak + 有界；RootHide arm64e 自包含。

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

// ---- tracked layers：weak 有界集合 + 重入标志 + 收集节流 ----
static NSHashTable *sfrTracked = nil;      // weakObjectsHashTable of CALayer
static int          sfrInWork = 0;         // 重入保护（hook 回调链防递归）
static double       sfrLastCollect = -1000.0;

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
    // Darwin 回调在非主线程：这里只重读偏好（纯全局变量赋值，线程安全），
    // 绝不碰 layer/CGPath。真正的圆角写回由下一次布局/动画的 hot path 在主线程完成。
    sfrForceReload = YES;
    sfrReloadPrefs(YES);
}

// ---- 连续半径：短边 60→288pt 线性插值，全程无阶跃 ----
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
    return rSmall + (rLarge - rSmall) * t;
}

// ---- mask.path 缓存（关联对象）：只存上次的 rad/w/h，避免无谓重建 CGPath ----
static const char *SFR_PATH_CACHE_KEY = "sfrPathCache";
static const char *SFR_LAST_RAD_KEY   = "sfrLastRad";

// ---- 给单个 layer 写圆角（hot path 核心，尽量便宜）----
// 关键：CALayer 属性修改默认带 0.25s 隐式动画（CATransaction），在文件夹开合的
// 逐帧动画里写 cornerRadius/mask.path 会创建新动画层，与系统 zoom 动画叠加 →
// 肉眼看到背景「先缩小再放大」的回弹。必须 setDisableActions:YES 让写入瞬时生效。
static void sfrRoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!sfrEnabled || !layer) return;
    CGFloat rad = sfrRadiusForBounds(bounds);
    if (rad <= 0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    @try {
        // 主体走 GPU 属性：每帧改 cornerRadius 极便宜，cornerCurve 连续无阶跃
        if ([layer respondsToSelector:@selector(setCornerCurve:)])
            layer.cornerCurve = kCACornerCurveContinuous;
        layer.masksToBounds = YES;
        layer.cornerRadius = rad;

        // mask.path 才是方形来源：仅当 mask 是 CAShapeLayer 且尺寸/半径真变化才重建
        CALayer *m = layer.mask;
        if (!m || ![m isKindOfClass:[CAShapeLayer class]]) return;
        CGRect mb = m.bounds;
        if (mb.size.width <= 0 || mb.size.height <= 0) return;

        NSDictionary *cache = objc_getAssociatedObject(layer, SFR_PATH_CACHE_KEY);
        CGFloat lr = [cache[@"w"] doubleValue];
        CGFloat lh = [cache[@"h"] doubleValue];
        NSNumber *lastRad = objc_getAssociatedObject(layer, SFR_LAST_RAD_KEY);
        BOOL changed = !cache
            || fabs(lr - mb.size.width) > 0.5
            || fabs(lh - mb.size.height) > 0.5
            || fabs([lastRad doubleValue] - rad) > 0.5;
        if (!changed) return;

        CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
        if (mr < 1) mr = 1;
        CAShapeLayer *sl = (CAShapeLayer *)m;
        sl.path = [UIBezierPath bezierPathWithRoundedRect:
                   CGRectMake(0, 0, mb.size.width, mb.size.height)
                                        cornerRadius:mr].CGPath;
        objc_setAssociatedObject(layer, SFR_PATH_CACHE_KEY,
            @{@"w":@(mb.size.width), @"h":@(mb.size.height)}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(layer, SFR_LAST_RAD_KEY, @(rad), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {
    } @finally {
        [CATransaction commit];
    }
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

// ---- cold：递归收集 sublayer（只登记，不写圆角）----
static void sfrFixLayerTree(CALayer *layer, int depth) {
    if (!layer || depth > 12) return;
    @try {
        const char *cn = object_getClassName(layer) ?: "";
        if (sfrIsFolderVisual(cn, NO, layer)) {
            if (sfrTracked.count < 32) [sfrTracked addObject:layer];
        }
        NSArray *subs = layer.sublayers ?: @[];
        for (NSUInteger i = 0; i < subs.count; i++) {
            CALayer *sub = [subs objectAtIndex:i];
            if ([sub isKindOfClass:[CALayer class]]) sfrFixLayerTree(sub, depth + 1);
        }
    } @catch (NSException *e) {}
}

// ---- cold：全树遍历一次，登记需要圆角的 layer（索引游标 BFS，无 O(n²)）----
static void sfrCollectTree(UIView *root) {
    if (sfrInWork || !root || ![root isKindOfClass:[UIView class]]) return;
    sfrInWork = 1;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 200;
        for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
            UIView *v = [queue objectAtIndex:i];   // O(1) 游标，不再 removeObjectAtIndex:0
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "";
            if (sfrIsFolderVisual(cn, (v == root), v.layer)) {
                if (sfrTracked.count < 32) [sfrTracked addObject:v.layer];
                sfrFixLayerTree(v.layer, 0);
            }
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
        sfrLastCollect = sfrNow();
    } @catch (NSException *e) {}
    sfrInWork = 0;
}

// ---- hot：逐帧只更新已登记的少数 layer，绝不碰整棵树 ----
static void sfrUpdateTracked(void) {
    if (!sfrEnabled || sfrInWork || !sfrTracked) return;
    sfrInWork = 1;
    @try {
        for (CALayer *layer in [sfrTracked allObjects]) {
            if (!layer) continue;
            sfrRoundOneLayer(layer, layer.bounds);
        }
        sfrLogOnce(1 << 5, "SFR 1.1.0 perf: tracked update, disableActions=1");
    } @catch (NSException *e) {}
    sfrInWork = 0;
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
// cold hook：创建/准备/layout 时收集；hot hook：逐帧只轻量更新 tracked。
// ====================================================================

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)cfg {
    id inst = %orig;
    if (inst) {
        sfrActiveFolderView = (UIView *)inst;
        sfrCollectTree((UIView *)inst);
    }
    return inst;
}
- (void)layoutSubviews {
    %orig;
    if (!sfrTracked.count || (sfrNow() - sfrLastCollect) > 1.0) sfrCollectTree((UIView *)self);
    sfrUpdateTracked();
}
- (void)setBounds:(CGRect)bounds { %orig; sfrUpdateTracked(); }
- (void)setFrame:(CGRect)frame { %orig; sfrUpdateTracked(); }
- (void)setCornerRadius:(double)r { %orig; sfrUpdateTracked(); }
%end

%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    sfrLogOnce(1 << 0, "SFR 1.1.0 active: setFloatyFolderCrossfadeFraction hook hit");
    sfrActiveFolderIcon = (UIView *)self;
    sfrUpdateTracked();
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    sfrActiveFolderIcon = (UIView *)self;
    if (view) {
        sfrActiveFolderView = (UIView *)view;
        sfrCollectTree((UIView *)view);
        sfrUpdateTracked();
    }
    sfrLogOnce(1 << 1, "SFR 1.1.0 active: prepareToCrossfadeWithFloatyFolderView hook hit");
}
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews {
    %orig;
    if (!sfrTracked.count) sfrCollectTree((UIView *)self);
    sfrUpdateTracked();
}
- (void)setBounds:(CGRect)bounds { %orig; sfrUpdateTracked(); }
- (void)setCornerRadius:(double)r { %orig; sfrUpdateTracked(); }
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
    sfrLogOnce(1 << 2, "SFR 1.1.0 active: zoom animator frame hook hit");
    sfrUpdateTracked();
}
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews {
    %orig;
    if (!sfrTracked.count) sfrCollectTree((UIView *)self);
    sfrUpdateTracked();
}
%end

%hook SBFolderIconView
- (void)layoutSubviews {
    %orig;
    if (!sfrTracked.count) sfrCollectTree((UIView *)self);
    sfrUpdateTracked();
}
%end

// SnowBoard 自定义文件夹窗口（若已 dlopen 则 %hook 生效；未加载则 Substrate 安全 no-op）
%hook SparkFolderWindow
- (void)layoutSubviews {
    %orig;
    if (!sfrTracked.count) sfrCollectTree((UIView *)self);
    sfrUpdateTracked();
}
%end

%ctor {
    %init;
    sfrTracked = [NSHashTable weakObjectsHashTable];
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
    sfrLogOnce(1 << 3, "SFR ctor: SBFolderRound 1.1.0 loaded into SpringBoard");
}
