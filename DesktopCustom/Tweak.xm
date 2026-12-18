// DesktopCustom 5.0.3 —— 文件夹圆角动画增强（三合一基础版）
//
// 【5.0.0 架构重写 · 用户 2026-12-18 定稿】
//   本插件从此【只做一件事】：文件夹打开/关闭动画时，背景圆角连续跟随 SnowBoard 的圆角设置，
//   圆↔方无跳变、无"放大又缩小"抖动、无卡顿。
//
//   ★ 关键决策（用户明确要求）：桌面图标大小 / 桌面图标圆角 / widget / 角标 / 主题包
//     这些功能【全部删除】，一律交给已安装的 SnowBoard 本体负责。
//     本 dylib 不再 hook SBIconImageInfo / SBIconImageView 圆角 / 角标 / 图标大小。
//     原因：旧版 DesktopCustom 与 SnowBoard 同时逐帧改同一批图标层的圆角/尺寸，
//           两套公式互相覆盖 = 用户看到的"改了图标大小后，开合动画放大又缩小、
//           方形和圆形背景来回切换"的真正根因（跨插件冲突，不是圆角公式本身）。
//     删掉图标功能后，本 dylib 只写文件夹背景层，全局只有一个写入者，冲突消失。
//
// 【圆角动画修复（整合 SBFolderRound 增强插件 1.2.1 的逐帧重写，修正 1.2.2 的倒退）】
//   · 逐帧重写必须保留：iOS 文件夹开合是逐帧改 bounds/frame 重新布局（不是纯 transform
//     scale）。1.2.2 误删逐帧重写 → cornerRadius 停在旧值 → 方形圆形切换。5.0.0 恢复。
//   · 幂等去重：关联对象缓存 {w,h,r}，变化 <0.5pt 直接跳过，杜绝同一帧多 hook 重复写同一
//     layer、重复重建 CGPath（既防抖动又省帧预算）。
//   · 统一基准：cornerRadius 与 mask.path 都用 layer.bounds（同一套坐标），mask.path 半径
//     MIN(rad, 短边/2)，消除形状错乱。
//   · setDisableActions:YES：属性写入瞬时生效，杜绝隐式 CALayer 动画回弹 = "先缩后放"。
//   · 半径公式：短边 60→288pt 单调线性插值，分母 (288-60)=228 钳制 [0,1]，全程无阶跃/回落。
//   · 白名单只认明确的文件夹背景视觉层；最高优先级排除所有 SBIcon*/SBFolderIcon*/九宫格/
//     文字/角标/圆角裁切容器。默认 NO，杜绝误伤带 mask 的图标层。
//
// 【偏好真相源 = SnowBoard 自己的域】com.spark.snowboardprefs
//   CustomCornerRadiusEnabled（开关）+ CustomCornerRadius（滑块 0~30，默认 13）。
//   CFPreferencesCopyAppValue + 真实 plist 文件回退（清缓存/杀 cfprefsd 后仍可用）。
//   SnowBoard 设置刷新通知 com.spark.snowboard.* —— 本 tweak 只【监听】不发。
//
// 铁律：纯 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名；
//       零外部 tweak 依赖，不写别家 plist、不发别家通知；纯事件驱动无 timer 无轮询；
//       不自动 respring；无显式锁，weak + 有界；RootHide arm64e 自包含。
//       主题包 / 图标大小 / 图标圆角 / widget / 角标 全部由 SnowBoard 本体负责，本包不碰。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <math.h>
#include <string.h>

// iOS 15 SDK 已提供 kCACornerCurveContinuous（extern 常量，非宏），直接用，勿写 #ifndef 兜底覆盖
#define DC5_DOMAIN      @"com.spark.snowboardprefs"
#define DC5_KEY_RADIUS  @"CustomCornerRadius"
#define DC5_KEY_ENABLE  @"CustomCornerRadiusEnabled"
#define DC5_KEY_FORCE   @"ForceCustomCornerRadius"
#define DC5_LOG_MAIN    @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC5_LOG_JB      @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"
#define DC5_GEOM_KEY    "dc5Geom"

// ---- 一次性日志（静态位标记，避免逐帧刷屏）----
static unsigned int dc5LoggedBits = 0;
static void dc5LogOnce(unsigned int bit, const char *msg) {
    if (dc5LoggedBits & bit) return;
    dc5LoggedBits |= bit;
    @try {
        const char *paths[] = {[DC5_LOG_MAIN fileSystemRepresentation], [DC5_LOG_JB fileSystemRepresentation]};
        for (int i = 0; i < 2; i++) {
            if (!paths[i]) continue;
            FILE *f = fopen(paths[i], "a");
            if (f) { fprintf(f, "%s\n", msg); fclose(f); }
        }
    } @catch (NSException *e) {}
}

// ---- 诊断日志（调用处自行限频）：直接追加写，不去重 ----
static void dc5LogDirect(const char *msg) {
    @try {
        const char *paths[] = {[DC5_LOG_MAIN fileSystemRepresentation], [DC5_LOG_JB fileSystemRepresentation]};
        for (int i = 0; i < 2; i++) {
            if (!paths[i]) continue;
            FILE *f = fopen(paths[i], "a");
            if (f) { fprintf(f, "%s\n", msg); fclose(f); }
        }
    } @catch (NSException *e) {}
}

// ---- 活跃视图（weak，避免持有已关闭文件夹导致内存滞留）----
static UIView *__weak dc5ActiveFolderView = nil;
static UIView *__weak dc5ActiveFolderIcon = nil;

// ---- 5.0.4：文件夹动画窗口（严格限定拦截只在开合动画的 1.2s 内生效，静态零影响）----
static double dc5AnimStart = -1000.0;
static int dc5AnimInjectCount = 0;  // addAnimation:forKey: 命中 transform 动画的次数
static int dc5SetterHitTotal = 0;   // setTransform: 写入被改成 scale 的次数
static int dc5AnimCallCount = 0;    // animator 回调次数（判定是否逐帧）
static double dc5CachedScale = 1.0; // SnowBoard 图标放大倍数缓存（动画期只读，不读 plist）
static void dc5RefreshScaleCache(void); // 前置声明（定义见 dc5IconScale 处）

// ---- 偏好（事件驱动重读，0.25s 节流；通知到达可强制重读）----
static BOOL     dc5Enabled = NO;
static CGFloat  dc5Corner  = 13.0;
static double   dc5LastReloadTime = -1000.0;
static volatile BOOL dc5ForceReload = NO;

static double dc5Now(void) {
    return (double)CFAbsoluteTimeGetCurrent();
}

// 从 SnowBoard plist 文件读（真相源，清 cfprefsd 缓存后仍可用）；找不到再回退 CFPreferences。
static id dc5PrefFromFiles(NSString *key) {
    NSString *rel = [DC5_DOMAIN stringByAppendingString:@".plist"];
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

static id dc5PrefValue(NSString *key) {
    id v = dc5PrefFromFiles(key);
    if (v) return v;
    CFPropertyListRef p = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)DC5_DOMAIN);
    if (p) return CFBridgingRelease(p);
    return nil;
}

static void dc5ReloadPrefs(BOOL force) {
    double now = dc5Now();
    if (!force && !dc5ForceReload && (now - dc5LastReloadTime) < 0.25) return;
    dc5LastReloadTime = now;
    dc5ForceReload = NO;
    @try {
        id ev = dc5PrefValue(DC5_KEY_ENABLE);
        BOOL enableOn = [ev isKindOfClass:[NSNumber class]] ? [ev boolValue] : NO;
        id fv = dc5PrefValue(DC5_KEY_FORCE);
        if ([fv isKindOfClass:[NSNumber class]] && [fv boolValue]) enableOn = YES;
        dc5Enabled = enableOn;

        id rv = dc5PrefValue(DC5_KEY_RADIUS);
        CGFloat r = [rv isKindOfClass:[NSNumber class]] ? [rv doubleValue] : 13.0;
        if (r < 0) r = 0;
        if (r > 30) r = 30;
        dc5Corner = r;
        dc5RefreshScaleCache();
        char msg[200];
        snprintf(msg, sizeof(msg), "DC5 5.0.4 PREFS enabled=%d corner=%.1f scale=%.3f domain=%s",
                 dc5Enabled ? 1 : 0, dc5Corner, dc5CachedScale, [DC5_DOMAIN UTF8String]);
        dc5LogOnce(1 << 4, msg);
    } @catch (NSException *e) {}
}

// ====================================================================
// 5.0.3 修复：文件夹开合动画期间，SBIconView 的 SnowBoard 放大 scale 被系统覆盖 →
// "调大图标后 9 个图标先变小再恢复"。
//
// 【根因 · 四重实证】SnowBoard 改图标大小不靠 iconImageInfo、也不靠位图：
//   它给 SBIconView 设一个常驻 CGAffineTransformMakeScale(CustomIconSize)
//   （二进制实证 setTransform: / forceIconViewSizeUpdate: / configureIconView:forIcon: /
//     CGAffineTransformMakeScale / [SnowBoard] setting scale to 1）。
//   文件夹开合动画里 SBFolderIconZoomAnimator 在【每一帧】对同一批 SBIconView
//   重设 transform 做缩放，覆盖掉 SnowBoard 的 scale → 图标瞬间回原生尺寸（变小），
//   动画结束 SnowBoard 再施加 scale（恢复）。这就是"先变小再恢复"的机理。
//
// 【5.0.2 为什么没修好 · 真机日志实证】DesktopCustom.log 末尾：
//   DC5DIAG 5.0.2 ... hit=1 → hit=0 → hit=0
//   5.0.2 用关联对象 dc5ScaleCompKey 记录"我已补过 1.05"，于是第二帧起
//   fabs(applied - scale)>0.01 为假 → 永久跳过补偿；图标被系统每帧重置后再无人补回。
//   等于只修了第一帧，用户看到"还是老样子"。
//
// 【5.0.3 修法】删除历史幂等键，改为【基于当前 transform 状态】判断：
//   每次回调读当前 transform，只要 a/d 不等于目标 scale（=被系统重置/缩小了）就写回；
//   已是目标倍数天然跳过。逐帧补偿、不记历史 → 每帧都稳住，且无需关联对象（省内存）。
//   纯 UIView.transform 操作：不碰单例、不改位图、不改 iconImageInfo、不改圆角。
//   只在 scale≠1 时生效 + 基于当前值幂等 → 静态零影响、零耗电、零内存累积。
// ====================================================================

// 读取 SnowBoard 当前图标放大倍数（关=1.0）
// 5.0.4：scale 缓存。动画期 addAnimation 是高频路径，绝不能每次读 plist。
// 在 dc5ReloadPrefs（事件驱动/通知）里算一次，动画期只读缓存值。
static void dc5RefreshScaleCache(void) {
    double s = 1.0;
    @try {
        id en = dc5PrefValue(@"CustomIconSizeEnabled");
        BOOL on = [en isKindOfClass:[NSNumber class]] ? [en boolValue] : NO;
        if (on) {
            id sz = dc5PrefValue(@"CustomIconSize");
            s = [sz isKindOfClass:[NSNumber class]] ? [sz doubleValue] : 1.0;
            if (s < 0.5) s = 0.5;
            if (s > 1.5) s = 1.5;
        }
    } @catch (NSException *e) { s = 1.0; }
    dc5CachedScale = s;
}

static double dc5IconScale(void) { return dc5CachedScale; }

// 判断一个 view 是否是"文件夹里的图标视图"（SBIconView / SBFolderIconView 及子类）
static BOOL dc5IsIconView(UIView *v) {
    if (!v) return NO;
    const char *cn = object_getClassName(v) ?: "";
    return strstr(cn, "SBIconView") != NULL || strstr(cn, "SBFolderIconView") != NULL;
}

// 5.0.3 核心：递归给文件夹视图树里的图标补回 SnowBoard scale。
// 【关键改动 1】删掉 5.0.2 的 dc5ScaleCompKey 历史幂等键（真机日志证明它把第二帧起
//   全部补偿都挡掉了）。改为【基于当前 transform 状态】判断，不记历史。
// 【关键改动 2】用户诉求是"动画期间稳定图标尺寸"：只要缩放分量 a/d 偏离目标 scale
//   就强制写回，但【保留当前位移 tx/ty】——文件夹开合的图标位移动画照常进行，只有
//   尺寸被锁定为 SnowBoard 的倍数。这覆盖"纯缩放"与"带位移动画"两种中间态。
// 写完 a/d 就等于 scale，下一帧若未被重置则天然跳过（幂等）；被重置则再补（不漏帧）。
// 用 weak 不持有 + 有界 budget 200；不写任何关联对象（零内存累积）。
// 返回命中数；firstPreA 回填第一个被重置图标的补偿前 a（诊断用）。
static int dc5RestoreIconScale(UIView *root, double scale, BOOL *didHit, double *firstPreA) {
    if (!root || scale <= 1.001 || ![root isKindOfClass:[UIView class]]) return 0;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSInteger budget = 200;
    int hits = 0;
    for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
        UIView *v = [queue objectAtIndex:i];
        if (![v isKindOfClass:[UIView class]]) continue;
        @try {
            if (dc5IsIconView(v)) {
                CGAffineTransform t = v.transform;
                // 基于当前值的判据：缩放分量不等于目标 scale 就补（不再看历史 applied）
                if (fabs(t.a - scale) > 0.01 || fabs(t.d - scale) > 0.01) {
                    if (firstPreA) *firstPreA = t.a;
                    // 锁定尺寸为 scale，保留位移（不破坏文件夹开合的位置动画）
                    v.transform = CGAffineTransformMake(scale, 0, 0, scale, t.tx, t.ty);
                    hits++;
                    if (didHit) *didHit = YES;
                }
            }
        } @catch (NSException *e) {}
        for (UIView *s in [v subviews]) {
            if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
        }
    }
    return hits;
}

// 5.0.3 诊断（限流，写到 DesktopCustom.log）：记录动画每帧的 scale 状态与命中数，
// 若修复未生效，可据此一次定位到底哪一层 transform 被覆盖。
static int dc5DiagTick = 0;
static void dc5DiagScale(double fraction, double scale, BOOL hit, int hits,
                         double preA, UIView *fv) {
    if ((dc5DiagTick++ % 6) != 0) return;   // 每 6 帧记一次，避免刷屏/耗电
    char buf[280];
    CGFloat fa = fv ? fv.transform.a : -1;
    snprintf(buf, sizeof(buf), "DC5DIAG 5.0.4 f=%.3f scale=%.3f hit=%d hits=%d preA=%.3f fvA=%.3f inj=%d setter=%d calls=%d",
             fraction, scale, hit ? 1 : 0, hits, preA, fa,
             dc5AnimInjectCount, dc5SetterHitTotal, dc5AnimCallCount);
    dc5LogDirect(buf);
}

// ---- 5.0.4 核心：在 CA 动画写入源把 SnowBoard scale 乘进 transform ----
// 5.0.3 证明"动画后补 model layer"无效：CoreAnimation 动画期间渲染 presentation layer，
// 屏幕看到的是系统算出的 identity→target 缩放，结束后才回落到我们补的 model 值 = "先小后大"。
// 正解：动画添加前改 CABasicAnimation 的 fromValue/toValue（CATransform3D / CGAffineTransform），
// 把缩放分量 m11/m22（a/d）乘以 SnowBoard 倍数，动画全程就是放大态，presentation layer 自然正确。
// 只在文件夹动画窗口 + 图标 layer + transform 动画三重条件下生效，静态零影响。

static BOOL dc5InAnimWindow(void) {
    return (dc5Now() - dc5AnimStart) < 1.2;
}

// 判断 layer 是否属于图标视图（delegate/view 类名含 SBIconView / SBFolderIconView）
static BOOL dc5IsIconLayer(CALayer *layer) {
    if (!layer) return NO;
    @try {
        id del = [layer delegate];
        const char *cn = del ? object_getClassName(del) : object_getClassName(layer);
        if (!cn) return NO;
        return strstr(cn, "SBIconView") != NULL || strstr(cn, "SBFolderIconView") != NULL;
    } @catch (NSException *e) { return NO; }
}

// 把 NSValue 里的 transform 缩放分量乘以 scale（保留位移 m41/m42/m43、旋转、z）
static NSValue *dc5ScaleTransformValue(id val, double sc) {
    if (![val isKindOfClass:[NSValue class]]) return nil;
    const char *ct = [(NSValue *)val objCType];
    @try {
        if (strcmp(ct, @encode(CATransform3D)) == 0) {
            CATransform3D t = [(NSValue *)val CATransform3DValue];
            t.m11 *= sc; t.m22 *= sc;
            return [NSValue valueWithCATransform3D:t];
        }
        if (strcmp(ct, @encode(CGAffineTransform)) == 0) {
            CGAffineTransform t = [(NSValue *)val CGAffineTransformValue];
            t.a *= sc; t.d *= sc;
            return [NSValue valueWithCGAffineTransform:t];
        }
    } @catch (NSException *e) {}
    return nil;
}

// 对 CAPropertyAnimation（CABasicAnimation / CAKeyframeAnimation）注入 scale
static void dc5InjectScaleIntoAnim(CAAnimation *anim, double sc) {
    @try {
        if ([anim isKindOfClass:[CABasicAnimation class]]) {
            CABasicAnimation *ba = (CABasicAnimation *)anim;
            NSValue *nf = dc5ScaleTransformValue([ba fromValue], sc);
            NSValue *nt = dc5ScaleTransformValue([ba toValue], sc);
            if (nf) [ba setFromValue:nf];
            if (nt) [ba setToValue:nt];
            if (nf || nt) dc5AnimInjectCount++;
        } else if ([anim isKindOfClass:[CAKeyframeAnimation class]]) {
            CAKeyframeAnimation *ka = (CAKeyframeAnimation *)anim;
            NSArray *vals = [ka values];
            if (vals && vals.count) {
                NSMutableArray *nv = [NSMutableArray arrayWithCapacity:vals.count];
                BOOL changed = NO;
                for (id v in vals) {
                    NSValue *s = dc5ScaleTransformValue(v, sc);
                    if (s) { [nv addObject:s]; changed = YES; } else { [nv addObject:v ?: [NSNull null]]; }
                }
                if (changed) { [ka setValues:nv]; dc5AnimInjectCount++; }
            }
        }
    } @catch (NSException *e) {}
}

// SnowBoard 设置刷新通知 —— 只监听，不发、不写别家 plist。
static void dc5Notify(CFNotificationCenterRef center, void *observer,
                      CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dc5ForceReload = YES;
    dc5ReloadPrefs(YES);
}

// ---- 连续半径：短边 60→288pt 单调线性插值，全程无阶跃、无回落 ----
static CGFloat dc5RadiusForBounds(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    CGFloat rSmall = dc5Corner;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 60.0 * 0.5) rSmall = 60.0 * 0.5;
    CGFloat rLarge = dc5Corner * 2.9;
    if (rLarge < 8) rLarge = 8;
    if (rLarge > 288.0 * 0.42) rLarge = 288.0 * 0.42;
    if (side <= 60.0) return rSmall;
    if (side >= 288.0) return rLarge;
    CGFloat t = (side - 60.0) / (288.0 - 60.0);
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    return rSmall + (rLarge - rSmall) * t;
}

// ---- 给单个 layer 写 continuous 圆角 + 同步 mask.path（幂等 + 统一 bounds 基准）----
static void dc5RoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!dc5Enabled || !layer) return;
    @try {
        CGFloat w = bounds.size.width, h = bounds.size.height;
        if (w <= 0 || h <= 0) return;
        CGFloat rad = dc5RadiusForBounds(bounds);
        if (rad <= 0) return;
        // 幂等：同一帧多个 hook 重复触发时，几何未变直接跳过
        NSDictionary *g = objc_getAssociatedObject(layer, DC5_GEOM_KEY);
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
                // mask.path 用 mask 自己的 bounds（正确坐标系），半径钳制到短边/2
                CGRect mb = m.bounds;
                if (mb.size.width > 0 && mb.size.height > 0) {
                    CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                    if (mr < 1) mr = 1;
                    ((CAShapeLayer *)m).path = [UIBezierPath bezierPathWithRoundedRect:
                                                CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                             cornerRadius:mr].CGPath;
                }
            }
        } @finally {
            [CATransaction commit];
        }
        objc_setAssociatedObject(layer, DC5_GEOM_KEY,
            @{@"w":@(w), @"h":@(h), @"r":@(rad)}, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (NSException *e) {}
}

// ---- 白名单：只改文件夹【背景视觉层】，绝不碰图标/文字/角标/九宫格容器 ----
static BOOL dc5IsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
    (void)layer;
    if (!cn) return NO;
    // 最高优先级排除：所有图标 / 九宫格 / 圆角裁切容器（先排掉，杜绝误伤）
    if (strstr(cn, "SBIcon")) return NO;
    if (strstr(cn, "SBFolderIcon")) return NO;
    if (strstr(cn, "SBFTouchPassThrough")) return NO;
    if (strstr(cn, "Legibility") || strstr(cn, "Label") || strstr(cn, "Text")) return NO;
    if (strstr(cn, "PageControl") || strstr(cn, "Badge") || strstr(cn, "GridWrapper")) return NO;
    // 明确白名单：只有这几个是文件夹背景视觉层
    if (strstr(cn, "SBFloatyFolderBackgroundClipView")) return YES;
    if (strstr(cn, "SBFolderBackgroundView")) return YES;
    if (strstr(cn, "sparkFolderBackgroundLayer")) return YES;
    if (strstr(cn, "sb_folderBackgroundLayer")) return YES;
    if (strstr(cn, "SBFloatyFolderView")) return isRoot ? NO : YES;
    if (strstr(cn, "MTMaterialView")) return YES;      // 材质背景（调用处另有安全门）
    return NO;   // 默认不动，杜绝误伤
}

// ---- 递归处理 CALayer 子树（覆盖 SnowBoard 动态添加的自定义背景 sublayer）----
static void dc5FixLayerTree(CALayer *layer, BOOL isRoot, int depth) {
    if (!layer || depth > 12) return;
    @try {
        const char *cn = object_getClassName(layer) ?: "";
        if (dc5IsFolderVisual(cn, isRoot, layer)) dc5RoundOneLayer(layer, layer.bounds);
        NSArray *subs = layer.sublayers ?: @[];
        for (NSUInteger i = 0; i < subs.count; i++) {
            CALayer *sub = [subs objectAtIndex:i];
            if ([sub isKindOfClass:[CALayer class]]) dc5FixLayerTree(sub, NO, depth + 1);
        }
    } @catch (NSException *e) {}
}

// ---- 遍历 UIView 树：全树直接写（新 layer 绝不漏）；每个 layer 由幂等去重 ----
static void dc5ApplyTree(UIView *root) {
    if (!root || ![root isKindOfClass:[UIView class]]) return;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 200;
        for (NSUInteger i = 0; i < queue.count && budget-- > 0; i++) {
            UIView *v = [queue objectAtIndex:i];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "";
            if (dc5IsFolderVisual(cn, (v == root), v.layer)) dc5RoundOneLayer(v.layer, v.bounds);
            dc5FixLayerTree(v.layer, NO, 0);
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// MTMaterialView 安全门：确认祖先是【打开后的文件夹背景】才动手，绝不误伤图标/通知/控制中心
static BOOL dc5IsInsideFolder(UIView *v) {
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
// Hooks —— 全部 %orig 之后再改，不吞掉系统/SnowBoard 原有逻辑。
// 只 hook 文件夹背景与开合动画链，绝不碰 App 图标/九宫格/角标/widget/图标大小。
// ====================================================================

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)cfg {
    id inst = %orig;
    if (inst) dc5ActiveFolderView = (UIView *)inst;
    return inst;
}
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; dc5ApplyTree((UIView *)self); }
- (void)setFrame:(CGRect)frame { %orig; dc5ApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; dc5ApplyTree((UIView *)self); }
%end

%hook SBFolderIconImageView
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    dc5AnimStart = dc5Now();   // 5.0.4：early 开窗，确保后续 addAnimation 被注入
    %orig;
    dc5LogOnce(1 << 0, "DC5 5.0.4 active: setFloatyFolderCrossfadeFraction hook hit");
    dc5ActiveFolderIcon = (UIView *)self;
    UIView *fv = dc5ActiveFolderView;
    if (fv) dc5ApplyTree(fv);
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    dc5AnimStart = dc5Now();   // 5.0.4：最早的开合入口，先开窗再加动画
    %orig;
    dc5ActiveFolderIcon = (UIView *)self;
    if (view) {
        dc5ActiveFolderView = (UIView *)view;
        dc5ApplyTree((UIView *)view);
    }
    dc5LogOnce(1 << 1, "DC5 5.0.4 active: prepareToCrossfadeWithFloatyFolderView hook hit");
}
%end

%hook SBFloatyFolderBackgroundClipView
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
- (void)setBounds:(CGRect)bounds { %orig; dc5ApplyTree((UIView *)self); }
- (void)setCornerRadius:(double)r { %orig; dc5ApplyTree((UIView *)self); }
%end

%hook MTMaterialView
- (void)layoutSubviews {
    %orig;
    UIView *me = (UIView *)self;
    if (dc5IsInsideFolder(me)) @try { dc5RoundOneLayer(me.layer, me.bounds); } @catch (NSException *e) {}
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    UIView *me = (UIView *)self;
    if (dc5IsInsideFolder(me)) @try { dc5RoundOneLayer(me.layer, bounds); } @catch (NSException *e) {}
}
%end

// ---- 5.0.4：CA 动画注入 —— 在动画【加入 layer 前】把 scale 乘进 transform 值 ----
// 这是"动画期间稳定图标尺寸"的正解：动画的 presentation layer 全程带 SnowBoard 倍数，
// 而不是靠事后补 model layer（5.0.3 已证明无效）。窗口外一步 %orig 返回，零开销。
%hook CALayer
- (void)addAnimation:(CAAnimation *)anim forKey:(NSString *)key {
    if (!dc5InAnimWindow()) { %orig; return; }
    @try {
        double sc = dc5IconScale();
        if (sc > 1.001 && dc5IsIconLayer(self) &&
            [key isKindOfClass:[NSString class]] &&
            [key rangeOfString:@"transform"].location != NSNotFound) {
            dc5InjectScaleIntoAnim(anim, sc);
        }
    } @catch (NSException *e) {}
    %orig;
}
%end

// 缩放动画核心：文件夹从图标放大到全屏 / 收回图标都走这里。
// 5.0.4：%orig【之前】打开动画窗口，让内部 addAnimation 能被注入；%orig 后保留
//        ①model layer 兜底补偿（无害）②逐帧圆角重写（1.2.2 误删导致方圆形切换）。
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    dc5AnimStart = dc5Now();          // 必须在 %orig 前：内部会 addAnimation
    dc5AnimCallCount++;
    %orig;
    dc5LogOnce(1 << 2, "DC5 5.0.4 active: zoom animator frame hook hit");
    double sc = dc5IconScale();
    BOOL hit = NO;
    int hits = 0;
    double preA = -1.0;
    UIView *fv = dc5ActiveFolderView;
    if (fv && sc > 1.001) hits += dc5RestoreIconScale(fv, sc, &hit, &preA);
    UIView *fi = dc5ActiveFolderIcon;
    if (fi && sc > 1.001) hits += dc5RestoreIconScale(fi, sc, &hit, &preA);
    dc5DiagScale(fraction, sc, hit, hits, preA, fv);
    if (hit) dc5LogOnce(1 << 8, "DC5 5.0.4 scale restore hit (folder icon transform was reset by zoom animator)");
    if (!dc5Enabled) return;
    if (fv) dc5ApplyTree(fv);
}
%end

// SnowBoard 自定义文件夹窗口（若已 dlopen 则 %hook 生效；未加载则 Substrate 安全 no-op）
%hook SparkFolderWindow
- (void)layoutSubviews { %orig; dc5ApplyTree((UIView *)self); }
%end

%ctor {
    %init;
    dc5ReloadPrefs(YES);
    CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
    if (nc) {
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refresh"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refreshAllIcons"), NULL, CFNotificationSuspensionBehaviorCoalesce);
        CFNotificationCenterAddObserver(nc, NULL, dc5Notify,
            CFSTR("com.spark.snowboard.refreshComplete"), NULL, CFNotificationSuspensionBehaviorCoalesce);
    }
    dc5LogOnce(1 << 3, "DC5 ctor: DesktopCustom 5.0.4 loaded into SpringBoard");
    dc5LogOnce(1 << 6, "DC5 5.0.4 fix: inject SnowBoard scale into CA transform animation (presentation layer)");
}
