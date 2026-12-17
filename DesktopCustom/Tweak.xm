// DesktopCustom 4.7.5  —— 自包含的桌面图标大小 / 桌面图标圆角 / 文件夹外框与动画圆角 tweak
//
// 【4.7.3 圆角全覆盖 —— DIAG-12 日志实证】
//  角标已正常（4.3.0 烘焙路线保留）。DIAG-12 铁证圆角没到位是三处覆盖盲点：
//   ① setImage: 里 `if (!model...) return` —— 文件夹内图标视图取不到 icon 模型就跳过烘焙，
//      所以"文件夹里面图标不是圆形"。改为只有明确 widget 才跳过，取不到 model 也照烘焙。
//   ② dcModelNoRounding 把 Folder 九宫格合成图无脑跳过 —— "从桌面看文件夹里的图标不圆"。
//      改为只跳 Widget；Folder 合成图走温和圆角（side*0.16，只裁四角，中间 3x3 安全）。
//   ③ 诊断 ROUNDIMG 只打前 3 条、GENSKIP 前 2 条，全被桌面 60x60 + widget 占满 —— 看不到
//      文件夹内/九宫格。改为按尺寸/模型去重，每个唯一值一条。
//   另修 CGContextDrawImage 方向：先翻转 CTM 再画，避免图标内容上下颠倒。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.3.0 对齐 Snowboard —— 圆角烘焙进位图，彻底终结"圆角 vs 角标"互斥】
//  DIAG-11 铁证：4.2.0 的圆角靠 SBIconImageView layer.masksToBounds=1 裁切实现，
//  而角标 (45,-11,26x26) 溢出容器边界 → BADGEUNCLIP 关掉 masks 角标才完整，
//  但一关图标就打回方形（日志末尾 SBIconImageView cr=27.0 masks=0）——
//  "桌面的角标对了，图标就会变成方形"正是这套互斥；打开文件夹后同样中招。
//  Snowboard 的 CustomCornerRadius（反汇编实证 roundedRectImageFromImage:withRadius: /
//  maskedImage:withRadius:）从不裁视图：图标位图生成后按目标半径做圆角裁剪、
//  把形状烘焙进像素，角标/文字是独立视图互不影响；文件夹九宫格里的小图标走同一条
//  SBIcon 生成链路，烘焙后预览天然变圆。
//  4.3.0 全套对齐：
//   ① SBIcon generateIconImageWithInfo:/iconImageWithInfo:/generateIconImage: 的
//      返回位图统一做圆角裁剪后处理（Folder/Widget 模型一律跳过，不误伤外框和小组件）；
//   ② SBIconImageView setImage: 兜底再裁一次（覆盖缓存位图绕过生成函数的链路）；
//   ③ 图标本体/文件夹容器 layer 不再 masksToBounds —— 角标缺角与方形互斥从根上消失；
//   ④ 设置变更调用 SBIconController refreshAllHomescreenIconsClearingCaches:
//      （Snowboard 实证刷新链）重建文件夹预览合成位图，九宫格小图标即时跟圆。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.2.0 角标缺角根治 —— DIAG(3) 日志实证】
//  DIAG(3) 铁证：BADGEGUARD frame=42,-11,29x26 superview=SBFolderIconImageView sb=60x60 smasks=1，
//  且 0 条 BADGEMOVE —— 4.1.0 改位置方向错了（角标本就在右上角外缘 -11）。真根因是父视图
//  masksToBounds=1 把溢出角标裁掉。本版：角标溢出图标容器边界时关该容器 masks（BADGEUNCLIP），
//  内层 MTMaterialView cr=27 保持圆角；诊断打前 4 个角标；位置兜底收敛为避免误伤。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.1.0 角标位置修复 —— DIAG-10 日志实证】
//  DIAG-10 铁证：4.0.0 三层 hook 全部命中（DIAG WIDGETCORNER 2220 行 / DIAG BADGEGUARD
//  2194 行 / DIAG GRIDCORNER 2191 行 / DIAG SCAN 2227-2247 行），但：
//   ① 角标仍压在图标里：旧 BADGEGUARD 只在 0x0 初始化时机打一次（frame=0,0,0x0
//      superview=nil），从没动过角标 frame。本版 hook SBIconBadgeView setFrame/layoutSubviews，
//      把落在图标内部的角标移到右上角外缘（x=sw-bw+10,y=-6），保留 layer 不裁切，加防递归。
//      诊断改为抓「有 superview 且尺寸有效」的真实位置 + 父视图裁切状态（DIAG BADGEGUARD），
//      移动时打 DIAG BADGEMOVE。
//   ② GRIDCORNER 诊断改打实际 rad=side*0.16（原打配置值 corner=26.8，实际 cr=7.2，易误判）。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.0.0 根因修复 —— DIAG-8 日志 + 三张真机截图实证】
//  DIAG-8 铁证：widget 开关 0→1→0 全程没有一条 DIAG WIDGETCORNER —— 4.0.0 的
//  dcIsWidgetContext 只查 view 类名（SBIconImageView/SBIconView 均无 "Widget" 字样），
//  但 iOS 15 小组件的【icon 模型】才是 SBWidgetIcon。识别永不命中 → 开关完全失效，
//  天气 widget 一直被当普通 App 套 side*0.48 大圆角把文字裁掉（截图3）。
//  三处修复：
//   ① widget 识别改为优先查 icon 模型类名（SBWidgetIcon），兜底仍查 view 链；
//      关闭时彻底还原原生（文字完整），开启时温和圆角且不 masks。诊断无条件打一次。
//   ② Sileo 角标被裁进图标内（截图2）：新增 dcIsBadgeOrLabel 安全门，Badge/Legibility
//      层一律还原、不套 mask。诊断 DIAG BADGEGUARD。
//   ③ 文件夹 9 宫格从桌面看仍方（截图2）：4.0.0 把容器完全还原成方角；本版改成
//      温和圆角 side*0.18，并新增 dcSetIconLayerRadius 同步写 mask.path —— 修复
//      "只写 cornerRadius、方形 mask.path 覆盖导致视觉仍方"。角标由②单独保护不回归。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.0.0 细节修复 —— DIAG-7 日志 + 真机截图实证】
//  DIAG-7 铁证：4.0.0 图标本体圆角已落地（DIAG ICONCORNER cr=25.6 side=60；
//  视图树 SBIconImageView b=60x60 cr=28.8 masks=1）。剩三处细节：
//   ① 桌面小组件圆角：widget 图标本体也是 SBIconImageView，被 4.0.0 的 dcRoundAppIcon
//      无差别套了 side*0.48 大圆角 + masksToBounds → 天气 widget 被裁成圆形、文字挡住
//      （用户截图2）。4.0.0 新增独立开关 WidgetCornerEnabled（默认关）：关闭时 widget
//      一律还原原生、绝不裁内容；开启时仅用 side*0.13 温和圆角且不用 masksToBounds，
//      内容 subview 完整保留。诊断串 DIAG WIDGETCORNER。
//   ② 文件夹右上角缺角/多角：文件夹图标本体容器（SBFolderIconImageView /
//      SBIconImageCrossfadeView 祖先下的 SBIconImageView b=55x55）被套大圆角 mask
//      把右上角角标/预览裁掉（截图1红箭头）。4.0.0 用 dcIsFolderIconContainer 沿祖先链
//      识别这类容器，一律不套 layer mask，保留原生 squircle + 角标完整。
//   ③ 文件夹里图标不圆：文件夹内 app 图标走位图 ccr 注入链路（3.6/3.7 已覆盖，
//      DIAG GEN/CACHE ccr 随滑块变化），排除容器 layer mask 后不再被误裁。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
//
// 【4.0.0 决定性修复 —— DIAG-6 日志实证：改圆角变的是"小组件"、图标本体没变】
//  DIAG-6 铁证：DIAG GEN iconImageWithInfo ccr=28.8(size60)/25.6 随滑块正确变化，
//  DIAG CACHE ccr 也跟着变 —— 3.6.0 的位图 ccr 注入【确实生效】；
//  但所有 App 图标 SBIconImageView b=60x60 cr=0.0 masks=0（行 405/526/716/779/832）纹丝不动，
//  真正变圆的是 SBFolderIconImageView / SBIconImageCrossfadeView / MTMaterialView cr=28.6 masks=1
//  —— 就是用户看到的"桌面小组件变了、图标没变"。
//  根因：iOS 15 桌面图标位图由系统按原生 squircle 画好并缓存，改 info 的 ccr 对【已缓存位图】
//  无效，purge 后仍按原生形状重画。3.6.0 只在生成函数入口改 ccr，缓存位图不会被滑块重烘焙。
//  4.0.0 修复：
//   ① 直接给【图标本体 SBIconImageView】layer 套 continuous 圆角 + masksToBounds，半径用
//      dcTargetCorner(自身 bounds) 按 60pt 基准等比（桌面/文件夹内/Dock/资源库一处全覆盖）；
//      layer 圆角是 GPU 裁剪不烘焙图片，滑块即时生效、零缓存依赖。诊断串 DIAG ICONCORNER。
//   ② 文件夹图标容器 SBFolderIconImageView / SBIconImageCrossfadeView 不再套 masks 裁切
//      —— 修掉"文件夹内图标从桌面看右上角被裁掉"的缺角；背景毛玻璃 MTMaterialView 仍保持圆角。
//   ③ 保留 3.6.0 位图 ccr 注入（对新生成图标仍有益）与 3.5.0 连续插值动画（已认可）。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。

//
// 【2.7.0 精准修复 —— 用户视频实证：文件夹开合动画中背景仍是方形、回桌面割裂】
//  2.6.0 只 hook 了 SBIconImageCrossfadeView 的少数回调，漏掉两个真机关键路径：
//   (a) 开合缩放动画真正逐帧走 SBFolderIconZoomAnimator 的 _performAnimationToFraction:...
//       —— 不 hook 它，动画中每一帧的背包矩形都由原生按方形/小圆角重画；
//   (b) 原生方形不是 layer.cornerRadius，而是 CAShapeLayer 的 mask.path（系统画圆角遮罩）。
//       只设 layer.cornerRadius 对 mask 无效，必须把 mask.path 也换成圆角路径。
//  2.7.0 补齐：逐帧动画 hook + 遍历视图树同时改 layer 圆角与 mask.path（都是 GPU 矢量，
//  不烘焙图片、无图片上下文、无卡顿）；按当前 bounds 实时算半径 → 连续跟随、圆/方不跳变。
//  只跳过 app 图标层 SBIconImageView，不影响图标本身。其余逻辑零改动。
//
// 【2.6.0 关键修复 —— 针对真机 2.2.0 反馈】
//  1) 2.2.0「改大小只有文件夹里的图标变」根因：2.2.0 只改了 iconImageInfo 结构体，
//     却没把新的 imageInfo 应用到主屏幕的 SBIconView 上。SBIconView 需要
//     -setIconImageInfo: 与 -_updateAfterManualIconImageInfoChangeInvalidatingLayout:
//     才会真正改变桌面图标的占位尺寸。2.6.0 在 refresh 里对 rootFolderController 的
//     每个 listView 里的 SBApplicationIcon 视图做这两步（对齐已真机验证的成熟实现）。
//  2) 2.2.0「圆角」反馈：设置项改名「启用图标圆角」；功能 = 桌面图标本身（continuousCornerRadius
//     写进 iconImageInfo）+ 文件夹外框背景（layer.cornerRadius continuous）同时变圆角。
//  3) 主屏幕/dock 配置按对象 identity 识别（listLayoutProvider / layoutForIconLocation:），
//     只缩放 root + dock，不动文件夹/App资源库配置。
//  4) 写入重入保护：自己写回的缩放值不被当成新的 native，杜绝二次缩放。
//
// 【安全】全部 Objective-C 方法级 hook（MSHookMessageEx），不改 __TEXT/PAC/chained fixups/签名。
// 【耗电】纯事件驱动：仅 ctor 与 settings.changed 通知时读偏好；无 NSTimer/CFRunLoopTimer/dispatch_source。
// 【零外部依赖】不依赖任何第三方插件/引擎。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <math.h>
#include <string.h>
#include <sys/types.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>

typedef struct {
    CGSize size;
    CGFloat scale;
    CGFloat continuousCornerRadius;
} SBIconImageInfo;

#define DC_DOMAIN   @"com.king.desktopcustom"
#define DC_NOTIFY   @"com.king.desktopcustom/settings.changed"
#define DC_LOG      @"/var/mobile/Library/Logs/DesktopCustom.log"
#define DC_LOG_JB   @"/var/jb/var/mobile/Library/Logs/DesktopCustom.log"
// 3.1.0 诊断专用：全新文件名，彻底区分新旧日志，避免误读旧文件
#define DC_DIAG_LOG    @"/var/mobile/Library/Logs/DesktopCustom-DIAG.log"
#define DC_DIAG_LOG_JB @"/var/jb/var/mobile/Library/Logs/DesktopCustom-DIAG.log"

@interface NSObject (DCExt)
+ (id)sharedInstance;
- (id)iconManager;
- (id)iconImageCache;
- (id)dockListView;
- (id)listLayoutProvider;
- (id)layoutForIconLocation:(id)location;
- (id)layoutConfiguration;
- (id)rootFolderController;
- (NSUInteger)iconListViewCount;
- (id)iconListViewAtIndex:(NSUInteger)index;
- (NSArray *)subviews;
- (id)icon;
- (SBIconImageInfo)iconImageInfo;
- (void)setIconImageInfo:(SBIconImageInfo)info;
- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls;
- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls;
- (void)clearCachedImages;
- (void)clearIconImageInfo;
- (void)updateImageAnimated:(BOOL)animated;
- (void)purgeAllCachedImages;
- (void)_updateAfterManualIconImageInfoChangeInvalidatingLayout:(BOOL)invalidate;
- (id)initWithFrame:(CGRect)frame;
- (id)initWithConfiguration:(id)configuration;
- (CGRect)bounds;
- (double)cornerRadius;
- (void)setCornerRadius:(double)radius;
- (id)backgroundView;
// 2.7.0：真机圆角/动画路径（selector 来自真机 SnowBoard 反汇编实证，仅字符串引用，零依赖）
- (void)updateCorners;
- (void)setMaskedCorners:(NSUInteger)corners;
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion;
- (void)prepareToCrossfadeImageWithView:(id)view crossfadeType:(NSInteger)type maskCorners:(BOOL)maskCorners trueCrossfade:(BOOL)trueCrossfade anchorPoint:(CGPoint)anchorPoint;
- (void)setBounds:(CGRect)bounds;
- (void)setFrame:(CGRect)frame;
// 4.0.0：对齐 SnowBoard —— 写回 iconImageInfo 后强制图标管理器重排，占位尺寸才会重算
- (void)setNeedsRelayout:(BOOL)needs;
- (void)relayout;
- (void)layoutIconListsWithAnimationType:(NSInteger)type forceRelayout:(BOOL)force;
- (void)applicationDidFinishLaunching:(id)application;
// 4.0.0：App 图标位图生成入口（圆角烘焙进位图的真正落地点）
- (id)generateIconImageWithInfo:(SBIconImageInfo)info;
- (id)iconImageWithInfo:(SBIconImageInfo)info;
- (id)imageForIcon:(id)icon imageInfo:(SBIconImageInfo)info;
- (id)iconImageInfo:(id)arg1;
@end

// ---- 事件驱动偏好 ----
static BOOL     dcEnabled      = YES;
static BOOL     dcSizeOn       = YES;
static BOOL     dcCornerOn     = YES;
static BOOL     dcFolderFollow = YES;
static BOOL     dcWidgetCornerOn = NO;   // 4.0.0：桌面小组件圆角独立开关，默认关闭（绝不误伤 widget）
static CGFloat  dcScale        = 1.0;
static CGFloat  dcCorner       = 13.0;

static void dcLog(const char *msg) {
    int fd = open([DC_LOG UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) fd = open([DC_LOG_JB UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    struct timeval tv; gettimeofday(&tv, NULL);
    char line[512];
    int n = snprintf(line, sizeof(line), "[%ld.%06ld] %s\n", (long)tv.tv_sec, (long)tv.tv_usec, msg);
    if (n > 0) (void)write(fd, line, (size_t)n);
    close(fd);
}

// 3.1.0 诊断日志：写到独立文件，确认新版是否真的加载
static void dcDiagLog(const char *msg) {
    int fd = open([DC_DIAG_LOG UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) fd = open([DC_DIAG_LOG_JB UTF8String], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    struct timeval tv; gettimeofday(&tv, NULL);
    char line[1024];
    int n = snprintf(line, sizeof(line), "[%ld.%06ld] %s\n", (long)tv.tv_sec, (long)tv.tv_usec, msg);
    if (n > 0) (void)write(fd, line, (size_t)n);
    close(fd);
}

// 3.1.0 运行时探针：只用 objc_getClass / instancesRespondToSelector 纯读取，
// 不 hook 任何新方法、不改任何行为，绝对安全。目的是回答：
//   (1) 我 hook 的那些类在这台 iOS 15.3.1 上到底存不存在；
//   (2) 那些方法到底有没有实现（存在性 ≠ 是否被调用，将被 hook 命中日志回答）。
static void dcDiagProbeClasses(void) {
    const char *clsNames[] = {
        "SBFloatyFolderView", "SBFolderIconImageView", "SBFolderIconView",
        "SBFolderIconBackgroundView", "SBFloatyFolderBackgroundClipView",
        "SBIconImageCrossfadeView", "SBFolderIconZoomAnimator",
        "SBFloatyFolderContentView", "SBFloatyFolderScrollView",
        "SBIconImageView", "SBIconView", "SBFolderView", "SBFolderController",
        "SBFolderIconZoomView", "SBIconZoomAnimator",
        // 4.0.0：图标位图生成入口（圆角烘焙的真正落地点）
        "SBIcon", "SBApplicationIcon", "SBHIconImageCache", NULL
    };
    const char *selNames[] = {
        "layoutSubviews", "bounds", "setBounds:", "cornerRadius", "setCornerRadius:",
        "_updateCornerMask", "prepareGeometry", "updateCorners", "setMaskedCorners:",
        "setFloatyFolderCrossfadeFraction:", "prepareToCrossfadeWithFloatyFolderView:allowFolderInteraction:",
        "prepareToCrossfadeImageWithView:crossfadeType:maskCorners:trueCrossfade:anchorPoint:",
        "_performAnimationToFraction:withCentralAnimationSettings:delay:alreadyAnimating:sharedCompletion:",
        "backgroundView", "mask", "setMask:",
        // 4.0.0：哪些生成入口真实存在（决定 DCIconGen 组是否 %init）
        "generateIconImageWithInfo:", "iconImageWithInfo:", "iconImageInfo", "purgeAllCachedImages", NULL
    };
    int ci = 0;
    for (; clsNames[ci]; ci++) {
        Class c = objc_getClass(clsNames[ci]);
        char buf[900];
        if (!c) {
            snprintf(buf, sizeof(buf), "DIAG PROBE class %-36s = MISSING", clsNames[ci]);
            dcDiagLog(buf);
            continue;
        }
        // 逐方法探测，拼一条紧凑日志
        size_t used = 0;
        buf[0] = '\0';
        snprintf(buf, sizeof(buf), "DIAG PROBE class %-36s = PRESENT", clsNames[ci]);
        used = strlen(buf);
        for (int si = 0; selNames[si] && used + 90 < sizeof(buf); si++) {
            BOOL has = [c instancesRespondToSelector:NSSelectorFromString([NSString stringWithUTF8String:selNames[si]])];
            if (has) {
                snprintf(buf + used, sizeof(buf) - used, " | %s", selNames[si]);
                used = strlen(buf);
            }
        }
        dcDiagLog(buf);
    }
}

// 3.1.0 视图树 dump：在动画/布局回调里把文件夹相关视图的结构打印出来，
// 直接看清楚"方形"到底是哪一层、layer 圆角与 mask 状态如何。
// 有次数与时间节流，避免刷屏与耗电。
static int   dcDiagDumpCount = 0;
static NSTimeInterval dcDiagLastDump = 0;

static void dcDiagDumpTree(UIView *root, const char *tag) {
    if (root == nil || ![root isKindOfClass:[UIView class]]) return;
    if (dcDiagDumpCount >= 6) return;                 // 整个会话最多 6 次
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - dcDiagLastDump < 0.4) return;            // 0.4s 节流
    dcDiagLastDump = now;
    dcDiagDumpCount++;

    char head[256];
    snprintf(head, sizeof(head), "DIAG TREE [%s] dump#%d root=%s bounds=%.0fx%.0f",
             tag, dcDiagDumpCount, object_getClassName(root) ?: "?",
             root.bounds.size.width, root.bounds.size.height);
    dcDiagLog(head);

    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        int budget = 80;                               // 最多 80 个节点
        while (queue.count && budget-- > 0) {
            UIView *v = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            CALayer *layer = v.layer;
            const char *cn = object_getClassName(v) ?: "?";
            CALayer *mask = layer.mask;
            const char *maskDesc = "none";
            char maskBuf[128];
            if (mask) {
                const char *mcn = object_getClassName(mask) ?: "?";
                const char *shape = ([mask isKindOfClass:[CAShapeLayer class]] &&
                                     ((CAShapeLayer *)mask).path != NULL) ? "path" : "nopath";
                snprintf(maskBuf, sizeof(maskBuf), "mask=%s/%s(%.0fx%.0f)", mcn, shape,
                         mask.bounds.size.width, mask.bounds.size.height);
                maskDesc = maskBuf;
            }
            const char *contents = "nil";
            id c = layer.contents;
            if (c) contents = [c isKindOfClass:[UIImage class]] ? "CGImage" : object_getClassName(c) ?: "obj";
            char line[700];
            snprintf(line, sizeof(line),
                     "DIAG   %-38s b=%.0fx%.0f cr=%.1f masks=%d %s contents=%s hidden=%d alpha=%.2f",
                     cn, v.bounds.size.width, v.bounds.size.height, layer.cornerRadius,
                     layer.masksToBounds, maskDesc, contents, v.hidden, v.alpha);
            dcDiagLog(line);
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {
        dcDiagLog("DIAG TREE dump exception");
    }
}

// 4.0.0：对齐 SnowBoard —— 整域一次读 + 主线程缓存。
// 旧版逐个 CFPreferencesCopyAppValue，设置面板连续写多个 key 时可能读到
// cfprefsd 尚未 flush 的旧值（日志里 scale 长期停在 1.00 就是这么来的）。
// 通知到达后先清缓存整域重读，热路径只读缓存，零 cfprefsd round-trip。
//
// 【4.7.3 根因修复 · 圆角/大小滑块不实时生效】重读改为【文件优先】。
// 真机铁证（DIAG-(6)）：settings.changed 通知到达、dcReloadPrefs 确实执行，
// 但连续两次 PREFS 日志 corner 仍停在改动前的 26.9 —— 值根本没读到新的。
// 原因：RootHide 下设置面板可能以 root 身份写自己的 cfprefsd 并镜像 plist 文件；
// SpringBoard(mobile) 的 cfprefsd 对这份跨用户文件改动作废式缓存——启动时读过一次
// 就永远回缓存旧值，旧实现里文件仅在"键缺失"时兜底，缓存命中即挡住新值。
// 面板每次改值都先全量落盘(dcMirrorPlist)再发通知，磁盘文件恒为最新真相源，
// 故这里以文件值覆盖 cfprefsd 缓存，仅文件里没有的键才回退 CFPreferences。
static NSDictionary *dcPrefsCache = nil;

static NSDictionary *dcLoadAllPrefs(void) {
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    // 真相源：面板 dcMirrorPlist 落盘的 plist（rootless/roothide 多路径，先读先用）
    NSString *rel = [DC_DOMAIN stringByAppendingString:@".plist"];
    for (NSString *base in @[@"/var/mobile/Library/Preferences",
                             @"/var/jb/var/mobile/Library/Preferences",
                             @"/var/root/Library/Preferences"]) {
        NSDictionary *fd = [NSDictionary dictionaryWithContentsOfFile:
                            [base stringByAppendingPathComponent:rel]];
        if (fd) { [m addEntriesFromDictionary:fd]; }
    }
    // cfprefsd 只兜底文件里没有的键（本进程缓存可能滞后，绝不能反向覆盖文件值）
    CFDictionaryRef d = CFPreferencesCopyMultiple(
        NULL, (__bridge CFStringRef)DC_DOMAIN,
        kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (d) {
        NSDictionary *cd = CFBridgingRelease(d);
        for (NSString *k in cd) {
            if (![m objectForKey:k]) { [m setObject:[cd objectForKey:k] forKey:k]; }
        }
    }
    return m;
}

static id dcPref(id key, id def) {
    id v = [dcPrefsCache objectForKey:key];
    return (v != nil) ? v : def;
}

static void dcReloadPrefs(void) {
    dcPrefsCache = dcLoadAllPrefs();
    dcEnabled      = [dcPref(@"Enabled",          @YES) boolValue];
    dcSizeOn       = [dcPref(@"IconSizeEnabled",  @YES) boolValue];
    dcCornerOn     = [dcPref(@"CornerEnabled",    @YES) boolValue];
    dcFolderFollow = [dcPref(@"FolderFollow",     @YES) boolValue];
    // 4.0.0：桌面小组件圆角独立开关，默认 NO —— 关闭时绝不改动任何 widget 层。
    dcWidgetCornerOn = [dcPref(@"WidgetCornerEnabled", @NO) boolValue];
    id s = dcPref(@"IconSize", @1.0);
    dcScale = [s isKindOfClass:[NSNumber class]] ? [s doubleValue] : 1.0;
    if (dcScale < 0.5) dcScale = 0.5;
    if (dcScale > 1.5) dcScale = 1.5;
    id r = dcPref(@"CornerRadius", @13.0);
    dcCorner = [r isKindOfClass:[NSNumber class]] ? [r doubleValue] : 13.0;
    if (dcCorner < 0) dcCorner = 0;
    if (dcCorner > 30) dcCorner = 30;
    dcLog("DesktopCustom 4.7.5 prefs reloaded");
    char pb[256];
    snprintf(pb, sizeof(pb), "DIAG PREFS enabled=%d sizeOn=%d cornerOn=%d follow=%d widget=%d corner=%.1f scale=%.2f",
             dcEnabled ? 1 : 0, dcSizeOn ? 1 : 0, dcCornerOn ? 1 : 0,
             dcFolderFollow ? 1 : 0, dcWidgetCornerOn ? 1 : 0, dcCorner, dcScale);
    dcDiagLog(pb);
}

static BOOL dcWantChange(void) { return dcEnabled && (dcSizeOn || dcCornerOn); }

static BOOL dcInfoValid(SBIconImageInfo info) {
    return info.size.width > 0 && info.size.height > 0 && info.scale > 0;
}

// 按当前偏好把原生 info 变成目标值。
// 4.0.0 · 对齐 SnowBoard configured_icon_image_info：size 按倍率等比缩放。
// 圆角改为【绝对控制】：滑块值即 continuousCornerRadius 在 60pt 桌面图标上的 pt 半径。
// 旧版用 native.continuousCornerRadius × (dcCorner/13.3)，一旦原生 ccr 为 0
// 或异常（真机上确实出现），圆角乘多少倍都是 0 → 桌面图标圆角永远不生效。
// iOS 60pt 图标原生 squircle 半径约 13pt，默认滑块 13 恰好还原原生观感；
// 拖到 30 明显更圆，拖到 0 变方，语义直观且可控。
//
// 【4.0.0 核心】App 图标圆角烘焙进位图，唯一权威入口是生成时的
// SBIconImageInfo.continuousCornerRadius。这里把"滑块半径(60pt 基准)"换算成
// 任意尺寸图标的目标 ccr —— 桌面 60pt、文件夹内缩略图、Dock、资源库全部通用。
// 用当前 info 的短边相对 60pt 等比缩放，避免给小图标套上 30pt 的巨型圆角。
// 返回 <0 表示本次不改（总开关关 / 圆角子开关关 / info 无效）。
static CGFloat dcTargetCorner(CGSize size) {
    if (!dcEnabled || !dcCornerOn) return -1;
    CGFloat side = MIN(size.width, size.height);
    if (side <= 0) return -1;
    CGFloat radius = dcCorner * (side / 60.0);
    if (radius < 0) radius = 0;
    // 4.3.0：上限放宽到短边一半 —— 滑块拖到 30(60pt 基准) 时得到【正圆】，
    // 而不是 0.48 上限的 28.8（近似圆但四角仍有小平边）。
    if (radius > side * 0.5) radius = side * 0.5;
    return radius;
}

static SBIconImageInfo dcConfigured(SBIconImageInfo native) {
    SBIconImageInfo info = native;
    if (!dcInfoValid(native)) return native;
    // 大小：与 SnowBoard 一致，按 dcScale 等比
    if (dcEnabled && dcSizeOn) {
        info.size = CGSizeMake(native.size.width * dcScale, native.size.height * dcScale);
    }
    // 圆角：绝对 pt 半径（60pt 基准），按当前尺寸等比；所有图标入口共用 dcTargetCorner
    if (dcEnabled && dcCornerOn) {
        CGFloat radius = dcTargetCorner(info.size);
        if (radius >= 0) info.continuousCornerRadius = radius;
    }
    return info;
}

// ---- native 记忆 + 写入重入保护 ----
static char dcNativeInfoKey;
static char dcNativeClassKey;
static BOOL dcWritingInfo = NO;

// 【4.7.5 根治"改图标大小后文件夹开合动画放大又缩小"】
// 因果链（用户实证：不开图标大小从没出现，一开就出现）：
//   getter 返回 native.size × scale（如 60×1.3=78pt）；
//   系统/动画把 78pt 经 setIconImageInfo: 写回 config；
//   旧 hook 在 dcWritingInfo=NO 时把 78pt 存成【新 native 基准】；
//   下次 getter 在 78 上再乘 1.3 → 101pt（放大）；config 重建/换 size class 基准丢失
//   又回落到 78pt（缩小）→ 开合动画反复读写 config，把基准漂移放大成肉眼忽大忽小。
// 修复：写回值若等于"当前基准 × scale"（即我们自己的产物）或等于基准本身，
//   一律【拒绝更新 native 基准】，只有明显不同的新尺寸才认作真实原生值。
// 这是幂等保护：无论写回发生多少次，基准恒定，尺寸不再二次缩放/回落。
static BOOL dcSizeClose(CGSize a, CGSize b) {
    return fabs(a.width - b.width) < 0.5 && fabs(a.height - b.height) < 0.5;
}
static int dcBaseGuardTick = 0;
static void dcBaseGuardLog(const char *where, CGSize incoming, CGSize native, CGSize configured) {
    if ((dcBaseGuardTick++ % 40) != 0) return;   // 节流，避免动画期间刷屏/耗电
    char buf[260];
    snprintf(buf, sizeof(buf), "DIAG NATIVEBASE guard=%s in=%.1f native=%.1f cfg=%.1f kept=%.1f scale=%.2f",
             where, incoming.width, native.width, configured.width, native.width, dcScale);
    dcDiagLog(buf);
}
static BOOL dcShouldUpdateNative(SBIconImageInfo incoming, SBIconImageInfo native) {
    if (!dcInfoValid(native)) return YES;
    SBIconImageInfo configured = dcConfigured(native);   // 我们 getter 的产物
    if (dcSizeClose(incoming.size, configured.size)) {
        dcBaseGuardLog("scaled-writeback", incoming.size, native.size, configured.size);
        return NO;  // 缩放回写 → 拒（否则 getter 再乘 scale = 逐次放大）
    }
    if (dcSizeClose(incoming.size, native.size)) return NO;      // 原生值本身 → 无需更新
    return YES;   // 真正的新原生尺寸 → 更新
}

static void dcStoreNative(id obj, const void *key, SBIconImageInfo info) {
    if (!obj || !dcInfoValid(info)) return;
    objc_setAssociatedObject(obj, key,
        [NSValue valueWithBytes:&info objCType:@encode(SBIconImageInfo)],
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static BOOL dcLoadNative(id obj, const void *key, SBIconImageInfo *out) {
    if (!obj) return NO;
    NSValue *v = objc_getAssociatedObject(obj, key);
    if (!v) return NO;
    [v getValue:out size:sizeof(*out)];
    return dcInfoValid(*out);
}
static SBIconImageInfo dcNativeForClass(id obj, NSUInteger cls, SBIconImageInfo fallback) {
    NSDictionary *d = objc_getAssociatedObject(obj, &dcNativeClassKey);
    NSValue *v = [d objectForKey:@(cls)];
    SBIconImageInfo out;
    if (v) {
        [v getValue:&out size:sizeof(out)];
        if (dcInfoValid(out)) return out;
    }
    return fallback;
}
static void dcSetNativeForClass(id obj, NSUInteger cls, SBIconImageInfo info) {
    if (!obj || !dcInfoValid(info)) return;
    NSMutableDictionary *d = objc_getAssociatedObject(obj, &dcNativeClassKey);
    if (!d) {
        d = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(obj, &dcNativeClassKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [d setObject:[NSValue valueWithBytes:&info objCType:@encode(SBIconImageInfo)] forKey:@(cls)];
}

// ---- root 配置 identity 识别：只动主屏幕，不动文件夹/资源库 ----
static __weak id dcRootCfg = nil;
static NSHashTable *dcRootCfgSetRef = nil;
static NSHashTable *dcOtherCfgSetRef = nil;

static NSHashTable *dcRootCfgSet(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dcRootCfgSetRef = [NSHashTable weakObjectsHashTable]; });
    return dcRootCfgSetRef;
}
static NSHashTable *dcOtherCfgSet(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dcOtherCfgSetRef = [NSHashTable weakObjectsHashTable]; });
    return dcOtherCfgSetRef;
}
static void dcRegisterRoot(id cfg) {
    if (!cfg) return;
    [dcOtherCfgSet() removeObject:cfg];
    [dcRootCfgSet() addObject:cfg];
    dcRootCfg = cfg;
}

// 【黑屏修复 2.6.0】本函数只允许在「SpringBoard 启动完成后」或「用户改设置」时调用，
// 绝不在 %ctor / iconImageInfo getter 内调用（否则触发递归访问私有单例导致黑屏）。
static BOOL dcResolvingRoot = NO;
static id dcRootConfigFromProvider(void) {
    if (dcResolvingRoot) return nil;         // 重入保护：杜绝递归
    dcResolvingRoot = YES;
    id cfg = nil;
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        id provider = nil;
        if (mgr && [mgr respondsToSelector:@selector(listLayoutProvider)]) provider = [mgr listLayoutProvider];
        if (!provider && ctrl && [ctrl respondsToSelector:@selector(listLayoutProvider)]) provider = [ctrl listLayoutProvider];
        if (provider && [provider respondsToSelector:@selector(layoutForIconLocation:)]) {
            id layout = [provider layoutForIconLocation:@"SBIconLocationRoot"];
            if (layout && [layout respondsToSelector:@selector(layoutConfiguration)])
                cfg = [layout layoutConfiguration];
        }
        if (cfg) dcRegisterRoot(cfg);
    } @catch (NSException *e) {
        dcLog("DesktopCustom 4.7.5 root config resolve exception");
        cfg = nil;
    }
    dcResolvingRoot = NO;
    return cfg;
}

// 【黑屏修复】纯被动查询：只在已注册集合里判断，绝不主动访问任何 SpringBoard 单例。
// getter 被 SpringBoard 高频调用，这里必须零副作用、零递归。
static BOOL dcIsRootConfig(id cfg) {
    if (!cfg) return NO;
    return (dcRootCfg == cfg || [dcRootCfgSet() containsObject:cfg]);
}

// ---- iconImageInfo 源头 hook（只缩放主屏幕 root 配置；folder/资源库不碰）----
%hook SBIconListGridLayoutConfiguration

- (id)copyWithZone:(NSZone *)zone {
    id copy = %orig;
    if (copy) {
        if ([dcRootCfgSet() containsObject:self]) dcRegisterRoot(copy);
        SBIconImageInfo n;
        if (dcLoadNative(self, &dcNativeInfoKey, &n)) dcStoreNative(copy, &dcNativeInfoKey, n);
        NSDictionary *d = objc_getAssociatedObject(self, &dcNativeClassKey);
        if (d) objc_setAssociatedObject(copy, &dcNativeClassKey, [d mutableCopy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return copy;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    if (!dcIsRootConfig(self)) return orig;
    SBIconImageInfo native;
    BOOL known = dcLoadNative(self, &dcNativeInfoKey, &native);
    if (!dcWantChange()) return known ? native : orig;
    if (!known) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcNativeInfoKey, native);
    }
    return dcConfigured(native);
}

- (void)setIconImageInfo:(SBIconImageInfo)info {
    // 4.7.5 基准幂等：系统把 getter 返回的已缩放值写回时，绝不把它存成新 native，
    // 否则 getter 再次乘 scale → 逐次放大；基准丢失又回落 → 开合动画忽大忽小。
    if (!dcWritingInfo && objc_getAssociatedObject(self, &dcNativeInfoKey)) {
        SBIconImageInfo native;
        if (dcLoadNative(self, &dcNativeInfoKey, &native)) {
            if (dcShouldUpdateNative(info, native)) dcStoreNative(self, &dcNativeInfoKey, info);
        } else {
            dcStoreNative(self, &dcNativeInfoKey, info);
        }
    }
    %orig;
}

- (SBIconImageInfo)iconImageInfoForGridSizeClass:(NSUInteger)cls {
    SBIconImageInfo orig = %orig;
    if (!dcIsRootConfig(self)) return orig;
    SBIconImageInfo native = dcNativeForClass(self, cls, orig);
    if (!dcInfoValid(native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcSetNativeForClass(self, cls, native);
    }
    if (!dcWantChange()) return native;
    return dcConfigured(native);
}

- (void)setIconImageInfo:(SBIconImageInfo)info forGridSizeClass:(NSUInteger)cls {
    // 4.7.5 基准幂等：同上，按 size class 的 native 基准也要拒绝缩放回写污染。
    if (!dcWritingInfo) {
        SBIconImageInfo native = dcNativeForClass(self, cls, info);
        if (dcInfoValid(native)) {
            if (dcShouldUpdateNative(info, native)) dcSetNativeForClass(self, cls, info);
        } else {
            dcSetNativeForClass(self, cls, info);
        }
    }
    %orig;
}

%end

// ---- 图标缓存同步（保留真机验证的 selector 实证；size 变化需清缓存）----
// 4.0.0：诊断节流计数器（cache getter 与生成 hook 共用），必须先于使用点声明
static int dcGenDiagTick = 0;

%hook SBHIconImageCache

- (id)initWithName:(id)name iconImageInfo:(SBIconImageInfo)info {
    if (!dcInfoValid(info)) return %orig;
    id inst = %orig(name, info);
    if (inst) dcStoreNative(inst, &dcNativeInfoKey, info);
    return inst;
}

- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo orig = %orig;
    SBIconImageInfo native;
    if (!dcLoadNative(self, &dcNativeInfoKey, &native)) {
        if (!dcInfoValid(orig)) return orig;
        native = orig;
        dcStoreNative(self, &dcNativeInfoKey, native);
    }
    // 【4.0.0 根因修复】旧版这里直接 return native，把滑块设的目标圆角丢掉了。
    // SpringBoard 生成缓存里的 App 图标位图时读这个 getter，拿到 native 的原生圆角
    // → 无论滑块怎么拖，桌面/文件夹内图标都不变（DIAG(2) 铁证）。
    // 只改 ccr（不动 size，避免误改通知/小组件缩略图尺寸）：按缓存自己的 info 尺寸
    // 用 dcTargetCorner 等比算目标圆角，桌面 60pt 与文件夹内小图标都跟随滑块。
    if (dcEnabled && dcCornerOn) {
        CGFloat r = dcTargetCorner(native.size);
        if (r >= 0) native.continuousCornerRadius = r;
    }
    // 节流诊断：证明 cache getter 真被调用且返回目标 ccr（下次日志判据）
    if ((dcGenDiagTick++ % 60) == 0) {
        char buf[200];
        snprintf(buf, sizeof(buf), "DIAG CACHE ccr=%.1f size=%.0fx%.0f corner=%.1f scale=%.2f",
                 native.continuousCornerRadius, native.size.width, native.size.height, dcCorner, dcScale);
        dcDiagLog(buf);
    }
    return native;
}

%end

// ====================================================================
// 【4.0.0 决定性修复】App 图标圆角的真正落地入口 —— 图标位图生成函数。
// DIAG(2) 铁证：滑块值一路正确到 apply（iconR 每次重算），但所有 App 图标
// SBIconImageView cr=0.0 masks=0 —— 圆角不在 layer，而是烘焙进位图。
// SnowBoard 只改 layout config 的 ccr；我们额外在【生成图标位图】时把 ccr
// 强制改成目标值，桌面 60pt / 文件夹内缩略图 / Dock / 资源库全部覆盖。
// 用 %group + 运行期响应性判断选择性 %init：selector 不存在时零 hook、绝无 %orig 崩溃。
// ====================================================================
static void dcDiagGen(const char *who, SBIconImageInfo info) {
    if ((dcGenDiagTick++ % 40) != 0) return;   // 节流，避免刷屏/耗电
    char buf[220];
    snprintf(buf, sizeof(buf), "DIAG GEN %s ccr=%.1f size=%.0fx%.0f corner=%.1f scale=%.2f",
             who, info.continuousCornerRadius, info.size.width, info.size.height, dcCorner, dcScale);
    dcDiagLog(buf);
}

// 生成图标前把 info 的 ccr 换成目标值；任何图标尺寸都按 60pt 基准等比缩放。
static SBIconImageInfo dcGenAdjust(SBIconImageInfo info, const char *who) {
    if (dcEnabled && dcCornerOn) {
        CGFloat r = dcTargetCorner(info.size);
        if (r >= 0) { info.continuousCornerRadius = r; dcDiagGen(who, info); }
    }
    return info;
}

// ====================================================================
// 【4.3.0 Snowboard 对齐核心 —— 位图烘焙圆角】
// Snowboard 不靠视图 masksToBounds（那会把溢出的角标裁掉 / 或被迫关裁切变回方形），
// 而是 roundedRectImageFromImage:withRadius:：拿到系统生成的图标位图后，用 CoreGraphics
// 在圆角(或正圆)路径里重画一遍，形状烘焙进像素。桌面 / 文件夹九宫格小图标 /
// 打开后的文件夹内图标 / Dock 全部来自同一条 SBIcon 生成链路，一处覆盖全部；
// 角标、文字是独立视图，天然不受影响。
// 只用 CG（不依赖 UIKit 图形上下文），后台线程生成图标也安全。
// ====================================================================
static char dcRoundAssocKey;      // 原图 → {radius_size → 烘焙结果} 的关联缓存
// 4.7.3：旧版 ROUNDIMG 只打前 3 条、GENSKIP 只打前 2 条，全被桌面 60x60 和 widget
// 占满 —— 文件夹内图标 / 九宫格的烘焙与跳过完全看不到（DIAG-12 诊断盲点）。
// 改为按尺寸 / 模型类名去重，每个唯一值打一条，覆盖桌面 / 文件夹内 / 九宫格所有尺寸。
// 【4.7.3 核心修复 · 不可逆烘焙】烘焙图 → 原始未烘焙图 的弱键映射。
// DIAG-13 根因：刷新时 setImage:/gen 传入的往往是【上一轮已裁过圆角的图】——四角
// 方形像素已丢失，再拿更大半径去裁也变不成正圆 → "滑块拉到 27/30 桌面图标没变化"。
// 烘焙前先回溯到原始图，保证任意半径都从干净像素重裁（静 → 圆角 → 正圆 全程可逆）。
// weak key 避免 原始图→缓存dict→烘焙图→原始图 的循环引用；纯内存映射，无轮询/timer。
static NSMapTable *dcPristineMap = nil;
// 4.7.3【DIAG-14 图标倒过来 + 圆角无效根因】：
// dcBakeContentsLayer 从 layer.contents 读到的是【已烘焙过的 CGImage】，重新构造
// UIImage 后丢失了 dcPristineMap 关联 → 从已烘焙(已翻转)图再裁 → 二次上下翻转=倒立；
// 且用 layer.contentsScale(=1.0) 把 180px 图当 180pt，26.5pt 半径只裁 26.5px(应 79px)
// → 圆角几乎不可见。建立 CGImage 指针 → 原始 UIImage(含正确 scale) 映射，显示层
// 烘焙前命中它回溯到干净原图，保证只翻一次 + radPx 正确。
static NSMutableDictionary *dcBakedCGOriginMap = nil;   // NSValue(CGImage*) → 原始 UIImage
// 4.7.3：ROUNDIMG 改为按【半径+尺寸】去重，滑块每次变化都打一条 ROUNDIMG rad=...，
// 下次日志可直接确认桌面 60x60 是否按新半径重新烘焙。
static NSMutableSet *dcRoundLoggedSizes = nil;
static NSMutableSet *dcSkipLoggedModels = nil;
static BOOL dcClipRoundLogged = NO;      // 4.7.3 原生裁切容器圆角诊断只打一次

// 4.7.3：只有 Widget 彻底跳过位图烘焙（用户明确：小组件保持系统原生、不裁切）。
// Folder 的九宫格合成预览图不再无脑跳过 —— 改为【温和整体圆角】（见 dcRoundImageResult）：
// 只裁合成图四角、中间 3x3 小格落在安全区内不受影响，这样从桌面看文件夹图标也能变圆。
static BOOL dcModelIsWidget(id model) {
    if (!model) return NO;
    const char *n = object_getClassName(model) ?: "";
    return strstr(n, "Widget") || strstr(n, "widget") || strstr(n, "WIDGET");
}
static BOOL dcModelIsFolder(id model) {
    if (!model) return NO;
    const char *n = object_getClassName(model) ?: "";
    return strstr(n, "Folder") || strstr(n, "folder");
}

// ====================================================================
// 【4.7.3 · Squircle 连续圆角曲线】对齐 SnowBoard / iOS 原生图标的超椭圆角。
// 普通 bezierPathWithRoundedRect / CGPathCreateWithRoundedRect 画的是【圆弧角】：
// 小半径时四角几乎方、到 side/2 突然正圆 —— 用户说的"除了圆就是方、没有渐变"。
// SnowBoard 用 kCACornerCurveContinuous（超椭圆 squircle, n≈5），从方到圆全程平滑。
// 这里用超椭圆参数方程生成 CGPath，供位图烘焙裁切，得到"渐变的团圆形状"。
// 超椭圆: |x/rx|^n + |y/ry|^n = 1  (n=5 接近 iOS continuous corner)
// ====================================================================
static CGPathRef dcSquirclePath(CGRect rect, CGFloat radius, NSUInteger stepsPerCorner) {
    CGMutablePathRef path = CGPathCreateMutable();
    CGFloat w = CGRectGetWidth(rect), h = CGRectGetHeight(rect);
    CGFloat x0 = CGRectGetMinX(rect), y0 = CGRectGetMinY(rect);
    if (w <= 0 || h <= 0) return path;
    radius = MIN(radius, MIN(w, h) * 0.5);
    if (radius <= 0.5) { CGPathAddRect(path, NULL, rect); return path; }

    // 每个角中心 + 起止角（UIKit/CG 坐标原点在左下，这里按 rect 局部顺时针构造）
    const CGFloat n = 5.0;
    const CGFloat invN = 2.0 / n;
    NSUInteger steps = stepsPerCorner ? stepsPerCorner : 12;

    // superellipse 点: cx + r*sgn(cos t)*|cos t|^invN , cy + r*sgn(sin t)*|sin t|^invN
    CGFloat cx, cy;
    // 右上角: center (x0+w-r, y0+h-r), t: 0 -> pi/2
    cx = x0 + w - radius; cy = y0 + h - radius;
    BOOL first = YES;
    for (NSUInteger i = 0; i <= steps; i++) {
        CGFloat t = (CGFloat)i / steps * (M_PI_2);
        CGFloat px, py;
        px = cx + radius * ((cos(t) >= 0) ? 1.0 : -1.0) * pow(fabs(cos(t)), invN);
        py = cy + radius * ((sin(t) >= 0) ? 1.0 : -1.0) * pow(fabs(sin(t)), invN);
        if (first) { CGPathMoveToPoint(path, NULL, px, py); first = NO; }
        else CGPathAddLineToPoint(path, NULL, px, py);
    }
    // 左上角: center (x0+r, y0+h-r), t: pi/2 -> pi
    cx = x0 + radius; cy = y0 + h - radius;
    for (NSUInteger i = 1; i <= steps; i++) {
        CGFloat t = M_PI_2 + (CGFloat)i / steps * (M_PI_2);
        CGFloat px = cx + radius * ((cos(t) >= 0) ? 1.0 : -1.0) * pow(fabs(cos(t)), invN);
        CGFloat py = cy + radius * ((sin(t) >= 0) ? 1.0 : -1.0) * pow(fabs(sin(t)), invN);
        CGPathAddLineToPoint(path, NULL, px, py);
    }
    // 左下角: center (x0+r, y0+r), t: pi -> 3pi/2
    cx = x0 + radius; cy = y0 + radius;
    for (NSUInteger i = 1; i <= steps; i++) {
        CGFloat t = M_PI + (CGFloat)i / steps * (M_PI_2);
        CGFloat px = cx + radius * ((cos(t) >= 0) ? 1.0 : -1.0) * pow(fabs(cos(t)), invN);
        CGFloat py = cy + radius * ((sin(t) >= 0) ? 1.0 : -1.0) * pow(fabs(sin(t)), invN);
        CGPathAddLineToPoint(path, NULL, px, py);
    }
    // 右下角: center (x0+w-r, y0+r), t: 3pi/2 -> 2pi
    cx = x0 + w - radius; cy = y0 + radius;
    for (NSUInteger i = 1; i <= steps; i++) {
        CGFloat t = 3 * M_PI_2 + (CGFloat)i / steps * (M_PI_2);
        CGFloat px = cx + radius * ((cos(t) >= 0) ? 1.0 : -1.0) * pow(fabs(cos(t)), invN);
        CGFloat py = cy + radius * ((sin(t) >= 0) ? 1.0 : -1.0) * pow(fabs(sin(t)), invN);
        CGPathAddLineToPoint(path, NULL, px, py);
    }
    CGPathCloseSubpath(path);
    return path;
}

// 按目标 pt 半径把位图重画成 squircle 圆角/近圆（4.7.3：从原始图重裁，任意半径可逆）。
static UIImage *dcRoundBitmapCG(UIImage *img, CGFloat radPt) {
    if (!img || !dcEnabled || !dcCornerOn || radPt < 0.5) return img;

    // 【4.7.3 核心】若传入的是我们上一轮烘焙过的图，回溯到原始未裁切图再重裁。
    // 否则拿已经掉角的位图去裁更大半径永远变不圆 —— DIAG-13"拉到最大没变化"根因。
    UIImage *source = img;
    BOOL didRebase = NO;
    if (dcPristineMap) {
        UIImage *orig = [dcPristineMap objectForKey:img];
        if ([orig isKindOfClass:[UIImage class]]) { source = orig; didRebase = YES; }
    }

    CGImageRef cg = source.CGImage;
    if (!cg) return img;
    size_t pw = CGImageGetWidth(cg), ph = CGImageGetHeight(cg);
    if (pw < 8 || ph < 8) return img;
    CGFloat sidePt = MIN(source.size.width, source.size.height);
    if (sidePt <= 0) sidePt = (CGFloat)MIN(pw, ph) / (source.scale > 0 ? source.scale : 1.0);
    CGFloat rad = MIN(radPt, sidePt * 0.5);
    if (rad < 0.5) return img;

    NSString *key = [NSString stringWithFormat:@"%.2f_%.0fx%.0f", rad, source.size.width, source.size.height];
    NSDictionary *cached = objc_getAssociatedObject(source, &dcRoundAssocKey);
    if ([cached isKindOfClass:[NSDictionary class]]) {
        UIImage *hit = [cached objectForKey:key];
        if (hit) {
            if (hit != img && dcPristineMap) [dcPristineMap setObject:source forKey:hit];
            // 4.7.3：缓存命中也要登记 CGImage→原始图，否则显示层回溯失败→二次翻转
            if (hit.CGImage && dcBakedCGOriginMap)
                [dcBakedCGOriginMap setObject:source forKey:[NSValue valueWithPointer:hit.CGImage]];
            return hit;
        }
    }

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, pw, ph, 8, 0, cs,
                                             kCGImageAlphaPremultipliedLast);
    if (!ctx) { CGColorSpaceRelease(cs); return img; }
    CGRect rect = CGRectMake(0, 0, (CGFloat)pw, (CGFloat)ph);
    // 位图像素坐标做裁剪路径（半径按 scale 换算到像素）
    CGFloat pxScale = (source.size.width > 0) ? (CGFloat)pw / source.size.width : 1.0;
    CGFloat radPx = rad * pxScale;
    // 4.7.3：squircle 连续圆角（超椭圆 n=5），对齐 SnowBoard 的渐变团圆形状。
    // 原先圆弧角在中间半径时几乎是方的、到 side/2 才突然变正圆，没有渐变。
    CGPathRef path = dcSquirclePath(rect, radPx, 12);
    CGContextAddPath(ctx, path);
    CGPathRelease(path);
    CGContextClip(ctx);
    // 方向修正：CGContextDrawImage 用 CG 左下原点，先翻转 CTM 再画，裁切路径已先应用且对称。
    CGContextTranslateCTM(ctx, 0, (CGFloat)ph);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextDrawImage(ctx, rect, cg);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    if (!out) return img;
    UIImage *result = [UIImage imageWithCGImage:out scale:source.scale
                                        orientation:UIImageOrientationUp];
    CGImageRelease(out);
    if (!result) return img;

    // 记录 烘焙图 → 原始图（weak key，无循环引用），供下次刷新从原始像素重裁。
    if (dcPristineMap) [dcPristineMap setObject:source forKey:result];
    // 4.7.3：额外建立 CGImage 指针 → 原始图映射，供显示层 contents 烘焙回溯。
    // 用 NSValue 包指针做 key；weak 语义由 value 持有原始图、key 是轻量指针值。
    if (dcBakedCGOriginMap) [dcBakedCGOriginMap setObject:source forKey:[NSValue valueWithPointer:out]];

    // 4.7.3：按【半径+尺寸】去重，滑块每次变化都打一条，直接证明重新烘焙发生。
    if (!dcRoundLoggedSizes) dcRoundLoggedSizes = [NSMutableSet set];
    NSString *rsize = [NSString stringWithFormat:@"%.1f_%.0fx%.0f", rad,
                       source.size.width, source.size.height];
    if (![dcRoundLoggedSizes containsObject:rsize]) {
        [dcRoundLoggedSizes addObject:rsize];
        char buf[260];
        snprintf(buf, sizeof(buf),
                 "DIAG ROUNDIMG 4.7.5 sq=1 %.0fx%.0f@%.1f rad=%.1f side=%.1f corner=%.1f radpx=%.1f rebase=%d",
                 source.size.width, source.size.height, source.scale, rad, sidePt, dcCorner, radPx,
                 didRebase ? 1 : 0);
        dcDiagLog(buf);
    }
    NSMutableDictionary *m = ([cached isKindOfClass:[NSDictionary class]] && cached.count < 32)
                             ? [cached mutableCopy] : [NSMutableDictionary dictionary];
    [m setObject:result forKey:key];
    objc_setAssociatedObject(source, &dcRoundAssocKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

// 4.7.3【DIAG-(5) 方向根治】UIKit 路径烘焙：方向由 UIKit 保证正立。
// dcRoundBitmapCG 用 CGContextDrawImage + CTM 翻转，对 setImage: 传入的 UIImage
// 正确（4.7.3 图标已正），但对从 layer.contents 读回的 CGImage 会二次翻转
// （4.5.2 倒立根因）。显示层写回改用 UIKit 绘制后，无论源是 setImage 原图还是
// contents 现场图，方向恒定正立，彻底消除 CG 坐标语义分歧。
static UIImage *dcRoundBitmapUI(UIImage *img, CGFloat radPt) {
    if (!img || !dcEnabled || !dcCornerOn || radPt < 0.5) return img;
    UIImage *source = img;
    BOOL didRebase = NO;
    if (dcPristineMap) {
        UIImage *orig = [dcPristineMap objectForKey:img];
        if ([orig isKindOfClass:[UIImage class]]) { source = orig; didRebase = YES; }
    }
    CGSize sz = source.size;
    CGFloat scale = (source.scale > 0) ? source.scale : 1.0;
    if (sz.width < 4 || sz.height < 4) return img;
    CGFloat side = MIN(sz.width, sz.height);
    CGFloat rad = MIN(radPt, side * 0.5);
    if (rad < 0.5) return img;

    NSString *key = [NSString stringWithFormat:@"uikt_%.2f_%.0fx%.0f", rad, sz.width, sz.height];
    NSDictionary *cached = objc_getAssociatedObject(source, &dcRoundAssocKey);
    if ([cached isKindOfClass:[NSDictionary class]]) {
        UIImage *hit = [cached objectForKey:key];
        if (hit) {
            if (hit != img && dcPristineMap) [dcPristineMap setObject:source forKey:hit];
            return hit;
        }
    }
    UIGraphicsBeginImageContextWithOptions(sz, NO, scale);
    if (!UIGraphicsGetCurrentContext()) { UIGraphicsEndImageContext(); return img; }
    CGRect rect = CGRectMake(0, 0, sz.width, sz.height);
    // 4.7.3：squircle 超椭圆连续圆角（symmetry 保证左上/左下坐标系形状一致）
    CGPathRef clipPath = dcSquirclePath(rect, rad, 12);
    CGContextRef uiCtx = UIGraphicsGetCurrentContext();
    CGContextAddPath(uiCtx, clipPath);
    CGContextClip(uiCtx);
    CGPathRelease(clipPath);
    [source drawInRect:rect];
    UIImage *result = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (!result) return img;
    if (dcPristineMap) [dcPristineMap setObject:source forKey:result];
    if (!dcRoundLoggedSizes) dcRoundLoggedSizes = [NSMutableSet set];
    NSString *rsize = [NSString stringWithFormat:@"uikt_%.1f_%.0fx%.0f", rad, sz.width, sz.height];
    if (![dcRoundLoggedSizes containsObject:rsize]) {
        [dcRoundLoggedSizes addObject:rsize];
        char buf[280];
        snprintf(buf, sizeof(buf),
                 "DIAG ROUNDIMG 4.7.5 sq=1 %.0fx%.0f@%.1f rad=%.1f side=%.1f corner=%.1f radpx=%.1f rebase=%d uikt=1",
                 sz.width, sz.height, scale, rad, side, dcCorner, rad * scale, didRebase ? 1 : 0);
        dcDiagLog(buf);
    }
    NSMutableDictionary *m = ([cached isKindOfClass:[NSDictionary class]] && cached.count < 32)
                             ? [cached mutableCopy] : [NSMutableDictionary dictionary];
    [m setObject:result forKey:key];
    objc_setAssociatedObject(source, &dcRoundAssocKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

// 生成/设置位图的统一后处理入口：model 是 SBIcon 实例或视图链上取到的 icon 模型。
// 4.7.3：只有 Widget 跳过（保持系统原生）；Folder 九宫格合成图走温和圆角。
static id dcRoundImageResult(id result, id model, const char *who) {
    if (!result || ![result isKindOfClass:[UIImage class]]) return result;
    if (!dcEnabled || !dcCornerOn) return result;
    if (dcModelIsWidget(model)) {
        // 按模型类名去重诊断：证明 widget 被正确跳过（用户要保持原生）
        if (!dcSkipLoggedModels) dcSkipLoggedModels = [NSMutableSet set];
        const char *mn = model ? (object_getClassName(model) ?: "?") : "nil";
        NSString *mkey = [NSString stringWithUTF8String:mn];
        if (![dcSkipLoggedModels containsObject:mkey]) {
            [dcSkipLoggedModels addObject:mkey];
            char buf[200];
            snprintf(buf, sizeof(buf), "DIAG GENSKIP %s model=%s", who, mn);
            dcDiagLog(buf);
        }
        return result;
    }
    UIImage *im = (UIImage *)result;
    CGFloat rad;
    if (dcModelIsFolder(model)) {
        // 九宫格合成预览图：只裁四角（side*0.16），中间 3x3 小格在安全区内不被伤。
        CGFloat side = MIN(im.size.width, im.size.height);
        rad = side * 0.16;
    } else {
        rad = dcTargetCorner(im.size);
    }
    if (rad < 0.5) return result;
    return dcRoundBitmapCG(im, rad);
}

// ====================================================================
// 【4.7.3 决定性修复 · DIAG-4】直接烘焙并显示层的 layer.contents。
// DIAG-4 铁证：滑块 corner=13→26.5 全部读到，ROUNDIMG rad=26.5 也打了，但
// 4.7.3 启动后 0 条 DIAG GEN —— 滑块变化时系统根本不重新生成图标位图，而是用
// 缓存旧图；setImage: 烘焙的圆角图随后被 crossfade 覆盖回原始方图。所以只有走
// layer 路径的 widget/文件夹背景在变，App 图标纹丝不动。
// 正解：在【最终显示层】SBIconImageView.layer.contents 上烘焙并写回，由布局回调
// 驱动（widget/文件夹背景能变已证明布局回调有效）。角标 SBIconBadgeView 是兄弟
// 视图、widget 由模型识别跳过，都不受影响。
// 幂等：关联对象记住 {原始图, 烘焙图, rad}；rad 与源图未变则跳过（不卡顿/不耗电）。
// rad 变化时从【原始图】重裁（而非已烘焙图），保证静→圆角→正圆全程可逆。
// ====================================================================
static char dcContentsOrigImgKey;    // layer/view → 原始未烘焙 UIImage（强持有，防悬空）
static char dcContentsBakedImgKey;   // layer → 上次写入的烘焙 UIImage
static char dcContentsRadKey;        // layer → 上次写入的 rad
static char dcContentsWrittenCGKey;  // layer → 上次写入的 CGImage(NSValue 指针)，判系统是否换图
static int  dcContentsBakeCount = 0; // 4.7.3：写回计数（真机实证：>1 证明幂等失效已修）
// 4.7.3【回归修复】缩放动画"时间戳"防抖：4.7.0 用永久 BOOL dcZoomAnimating，
// 但缩放动画常被中断(收起时 fraction 未走到 0/1)，标志永远卡在 YES → 之后所有
// contents 写回被挡死 → 拖滑块只有 ROUNDIMG 没有 CONTENTSBAKE（DIAG-19 铁证）。
// 改用时间戳：每帧刷新 dcLastZoomFrameTime，仅当距今很近(<0.25s)才跳过写回，
// 动画一停即自动恢复，绝不卡死；纯读时钟、不启 timer，符合零耗电铁律。
static double dcLastZoomFrameTime = -1000.0;
static double dcNowSec(void) {
    struct timeval tv; gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}
// 前置声明：定义在下方，这里先引用（C 需要先声明后使用）
static id dcIconModelOfView(UIView *v);
static BOOL dcIsWidgetContext(UIView *v);

// 4.7.3【DIAG-17 决定性根因修复】旧版的幂等只比较 rad：
//   `if (bakedImg && lastRad && fabs(lastRad-rad)<0.3) return;`
// 真机证据：CONTENTSBAKE 全文仅 1 条、ROUNDIMG rad=27 有打、视图树 SBIconImageView
// contents=__NSCFType。含义是：我们烘焙写回过一次，随后系统 crossfade 把 layer.contents
// 换成原始方图(私有类型)，但 rad 一直 27 没变 → 幂等直接 return → 再也不写回 →
// 屏幕上永远是系统方图，滑块拖到天边也不变。这就是"烘焙做了却没效果"的确切原因。
//
// 本版幂等改为双重判据：半径未变【且】当前 contents 仍是我们上次写入的那张 CGImage
// 才跳过；一旦系统换回方图/私有类型(指针不等)，即使 rad 没变也立即重新烘焙写回。
// 源图严格只用 setImage: 保存的正立原图(或 dcPristineMap/dcBakedCGOriginMap 回溯)，
// 绝不从被污染的 contents 读，杜绝二次翻转；dcRoundBitmapUI 内部有 {rad,size} 缓存，
// 重写命中缓存仅是一次 CGImage 指针赋值，无重复绘制开销，不耗电。
static void dcBakeContentsLayer(UIView *v) {
    if (!v || !dcEnabled || !dcCornerOn) return;
    // 4.7.3：仅当正处于缩放动画(<0.25s 内有帧)才跳过写回，杜绝九宫格收缩；
    // 用时间戳自动过期，动画一停立即恢复，避免 4.7.0 的 BOOL 卡死回归。
    if (dcNowSec() - dcLastZoomFrameTime < 0.25) return;
    if (dcIsWidgetContext(v)) return;
    id model = dcIconModelOfView(v);
    if (dcModelIsWidget(model)) return;
    CALayer *layer = v.layer;
    if (!layer) return;
    CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
    if (side <= 0) return;
    CGFloat rad = dcTargetCorner(v.bounds.size);
    if (rad < 0.5) return;

    id curContents = layer.contents;
    CGImageRef curCG = NULL;
    if (curContents && CFGetTypeID((__bridge CFTypeRef)curContents) == CGImageGetTypeID())
        curCG = (__bridge CGImageRef)curContents;

    // 真·幂等：半径没变 且 contents 仍是我们写入的那张烘焙图 → 零开销跳过。
    NSNumber *lastRad = objc_getAssociatedObject(layer, &dcContentsRadKey);
    NSValue *written = objc_getAssociatedObject(layer, &dcContentsWrittenCGKey);
    CGImageRef writtenCG = written ? (CGImageRef)[written pointerValue] : NULL;
    if (lastRad && written && writtenCG && curCG && writtenCG == curCG &&
        fabs([lastRad doubleValue] - rad) < 0.3) {
        return;
    }

    // 源图：唯一可靠来源 = setImage: 保存的 pristine 正立原图（layer → view 双读）。
    UIImage *src = objc_getAssociatedObject(layer, &dcContentsOrigImgKey);
    if (![src isKindOfClass:[UIImage class]] || !src.CGImage)
        src = objc_getAssociatedObject(v, &dcContentsOrigImgKey);
    const char *srcTag = "orig";
    if (![src isKindOfClass:[UIImage class]] || !src.CGImage) {
        // 兜底 1：当前 CGImage 经 dcBakedCGOriginMap 反查原始正立图
        if (curCG) {
            UIImage *origin = dcBakedCGOriginMap
                ? [dcBakedCGOriginMap objectForKey:[NSValue valueWithPointer:curCG]] : nil;
            if ([origin isKindOfClass:[UIImage class]] && origin.CGImage) {
                src = origin; srcTag = "map";
            }
        }
        // 兜底 2：现场 CGImage 按真实像素比构造（仅当上一步没拿到）
        if (![src isKindOfClass:[UIImage class]] || !src.CGImage) {
            id contents = layer.contents;
            CGImageRef cg = NULL;
            if (contents && CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID())
                cg = (__bridge CGImageRef)contents;
            if (!cg) return;   // 私有 __NSCFType 且无原图可用，本轮放弃、下次 layout 再试
            CGFloat realScale = (v.bounds.size.width > 0)
                              ? (CGFloat)CGImageGetWidth(cg) / v.bounds.size.width
                              : (layer.contentsScale > 0 ? layer.contentsScale : 1.0);
            if (realScale < 0.5) realScale = 1.0;
            src = [UIImage imageWithCGImage:cg scale:realScale orientation:UIImageOrientationUp];
            srcTag = "contents";
        }
    }
    if (![src isKindOfClass:[UIImage class]] || !src.CGImage) return;

    UIImage *baked = dcRoundBitmapUI(src, rad);
    CGImageRef outCG = baked.CGImage;
    if (!outCG) return;
    layer.contents = (__bridge id)outCG;
    // 记忆刚写入的 CGImage 指针：下一轮据此判断系统是否把 contents 换回了方图。
    objc_setAssociatedObject(layer, &dcContentsWrittenCGKey,
                             [NSValue valueWithPointer:outCG], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(layer, &dcContentsBakedImgKey, baked, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(layer, &dcContentsRadKey, @(rad), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dcContentsBakeCount++;

    if (dcContentsBakeCount <= 3) {
        char buf[280];
        snprintf(buf, sizeof(buf),
                 "DIAG CONTENTSBAKE 4.7.5 #%d %.0fx%.0f@%.1f rad=%.1f src=%s w=%d",
                 dcContentsBakeCount, side, side, src.scale, rad, srcTag, writtenCG ? 1 : 0);
        dcDiagLog(buf);
    }
}

// 三个独立组：各自只在对应 selector 真实存在时 %init，绝不 %orig 不存在的方法。
// 4.3.0：入口继续注入 ccr（对新生成路径有益），出口统一做位图烘焙圆角 —— 后者才是
// Snowboard 式、无法被系统缓存/重画路径无视的决定性手段。Folder/Widget 模型双向跳过。
%group DCIconGenA
%hook SBIcon
- (id)generateIconImageWithInfo:(SBIconImageInfo)info {
    SBIconImageInfo out = dcModelIsWidget(self) ? info : dcGenAdjust(info, "generateIconImage");
    return dcRoundImageResult(%orig(out), self, "genA");
}
%end
%end

%group DCIconGenB
%hook SBIcon
- (id)iconImageWithInfo:(SBIconImageInfo)info {
    SBIconImageInfo out = dcModelIsWidget(self) ? info : dcGenAdjust(info, "iconImageWithInfo");
    return dcRoundImageResult(%orig(out), self, "genB");
}
%end
%end

// Snowboard 反汇编实证 SBIcon 还存在 generateIconImage:（图标格式/尺寸快捷生成口，
// 文件夹九宫格合成小图可能走这里）。参数原样透传，只烘焙返回值。
%group DCIconGenC
%hook SBIcon
- (id)generateIconImage:(id)arg {
    return dcRoundImageResult(%orig(arg), self, "genC");
}
%end
%end

// ---- 图标视图：保留 push 图片刷新（真机验证过的 selector）----
static NSHashTable *dcImageViews = nil;
static NSHashTable *dcFolderViews = nil;

// ====================================================================
// 【4.0.0 决定性修复 —— DIAG-6 日志实证】为什么"圆角只改到小组件、图标没变"
//  日志铁证：DIAG GEN iconImageWithInfo ccr=28.8(size60) / 25.6 随滑块正确变化，
//  DIAG CACHE ccr 也跟着变 —— 位图 ccr 注入【确实生效】；但视图树里所有
//  SBIconImageView b=60x60 cr=0.0 masks=0（行 405/526/716/779/832…）纹丝不动，
//  真正变圆的是 SBFolderIconImageView / SBIconImageCrossfadeView / MTMaterialView
//  cr=28.6 masks=1 —— 就是用户说的"小组件变了、图标没变"。
//  根因：iOS 15 桌面 App 图标的圆角是【系统按原生 squircle 画进位图并缓存】的，
//  改 info 的 ccr 对【已缓存的位图】无效；purge 后系统仍按原生形状重画。
//  4.0.0 只在生成函数入口改 ccr，缓存位图不会被滑块实时重烘焙 → 视觉零变化。
//  正解（唯一即时、可控、视觉必现路径）：直接给【图标本体视图 SBIconImageView】
//  的 layer 套连续圆角 + masksToBounds，半径用 dcTargetCorner(自身 bounds) 按 60pt
//  基准等比 —— 桌面图标、文件夹内图标、Dock、资源库图标全是 SBIconImageView，
//  一处覆盖全部。layer 圆角是 GPU 裁剪，不烘焙图片，滑块即时生效、零缓存依赖。
//  铁律：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
// ====================================================================
static BOOL dcIconCornerLogged = NO;
static BOOL dcWidgetCornerLogged = NO;
static BOOL dcBadgeGuardLogged = NO;

// 4.0.0 根因修复：iOS 15 桌面小组件的【view 类名链里根本没有 Widget 字样】——
// widget 本体就是普通 SBIconImageView + SBIconView，只有它对应的【icon 模型】
// 类名才是 SBWidgetIcon / SBWidgetApplicationIcon。4.0.0 只查 view 类名，
// 导致 DIAG WIDGETCORNER 一次都没打印、开关 0/1 完全无效、天气组件一直被当
// 普通 App 套 side*0.48 大圆角裁掉文字。本版改为优先查 icon 模型。
static id dcIconModelOfView(UIView *v) {
    UIView *cur = v;
    @try {
        for (int i = 0; i < 10 && cur; i++) {
            if ([cur respondsToSelector:@selector(icon)]) {
                id m = [(id)cur icon];
                if (m && m != (id)cur && [m isKindOfClass:[NSObject class]]) return m;
            }
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return nil;
}

static BOOL dcIsWidgetContext(UIView *v) {
    // ① 首选：icon 模型类名（SBWidgetIcon 等）—— 真机唯一可靠信号
    id icon = dcIconModelOfView(v);
    if (icon) {
        const char *icn = object_getClassName(icon) ?: "";
        if (strstr(icn, "Widget") || strstr(icn, "widget") || strstr(icn, "WIDGET")) return YES;
    }
    // ② 兜底：view 类名/祖先链（覆盖 SBWidgetIconView / WidgetKit 等旧路径）
    UIView *cur = v;
    int depth = 0;
    @try {
        while (cur && depth++ < 8) {
            const char *cn = object_getClassName(cur) ?: "";
            if (strstr(cn, "Widget") || strstr(cn, "widget") || strstr(cn, "WIDGET")) return YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return NO;
}

// 4.0.0：角标/文字层保护——角标被裁进图标内部的元凶是 layer mask 作用到了
// Badge/Legibility 子层。识别到这些层一律不套圆角、不设 masksToBounds。
static BOOL dcIsBadgeOrLabel(UIView *v) {
    UIView *cur = v;
    @try {
        for (int i = 0; i < 4 && cur; i++) {
            const char *cn = object_getClassName(cur) ?: "";
            if (strstr(cn, "Badge") || strstr(cn, "Legibility") ||
                strstr(cn, "_UILegibility") || strstr(cn, "Notification")) return YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return NO;
}

// 4.0.0：文件夹图标本体容器（桌面看到的那个圆角方块）。
// 4.0.0 把它当普通 SBIconImageView 套了 side*0.48 的大圆角 + masksToBounds，
// 把右上角角标 / 9 宫格预览裁掉 —— 用户说的"右上角缺一角/多一角"。
// 它原生就自带 squircle 圆角，绝不能再用 layer mask 裁其内容。
static BOOL dcIsFolderIconContainer(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    @try {
        while (cur && depth++ < 6) {
            const char *cn = object_getClassName(cur) ?: "";
            if (strstr(cn, "SBFolderIconImageView")) return YES;
            if (strstr(cn, "SBIconImageCrossfadeView")) return YES;
            if (strstr(cn, "SBIconBadgeView") || strstr(cn, "SBDarkeningImageView")) return YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return NO;
}

static void dcRestoreIconLayer(CALayer *layer) {
    layer.masksToBounds = NO;
    if ([layer respondsToSelector:@selector(setCornerRadius:)]) layer.cornerRadius = 0;
}

// 4.0.0：给一个 layer 同步写 cornerRadius + cornerCurve + mask.path。
// 图标本体通常无 mask（dump=none），但部分系统版本给 SBIconImageView 挂了
// CAShapeLayer 遮罩，只写 cornerRadius 会被方形 mask 覆盖 → 视觉仍方。
static void dcSetIconLayerRadius(CALayer *layer, CGFloat rad) {
    if (!layer) return;
    @try {
        if ([layer respondsToSelector:@selector(setCornerCurve:)])
            layer.cornerCurve = kCACornerCurveContinuous;
        layer.cornerRadius = rad;
        CALayer *m = layer.mask;
        if (m && [m isKindOfClass:[CAShapeLayer class]]) {
            CAShapeLayer *sl = (CAShapeLayer *)m;
            CGRect mb = m.bounds;
            if (mb.size.width > 0 && mb.size.height > 0) {
                CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                if (mr < 1) mr = 1;
                sl.path = [UIBezierPath bezierPathWithRoundedRect:
                           CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                cornerRadius:mr].CGPath;
            }
        }
    } @catch (NSException *e) {}
}

// ====================================================================
// 【4.7.3 决定性方案 · DIAG-16 视图树铁证】图标圆角改走"原生裁切容器"GPU layer 路线。
//
// 视图树铁证（DIAG-16 crossfade-layout dump）：
//   SBIconImageCrossfadeView  →  UIView(masks=1, 60x60)  →  SBIconImageView(contents=__NSCFType)
// 4.3.0~4.7.3 位图烘焙路线之所以失败：SBIconImageView.layer.contents 在真机是私有
// __NSCFType（非 CGImage），dcBakeContentsLayer 里 `if (!cg) return` 让写回只成功一次
// （CONTENTSBAKE 全文仅 1 条），之后系统用私有 contents 覆盖，圆角丢失、滑块不跟随。
//
// 真正把图标裁成方形的是【SBIconImageView 的父 UIView 容器，masksToBounds=1】—— 系统原生
// 就用它裁图标圆角。日志里出现过 `UIView b=60x60 cr=27.0 masks=1`，证明给它设圆角图标即圆。
// GPU layer 圆角实时跟随滑块、不受 contents/crossfade/缓存影响、不会二次翻转；且角标
// SBIconBadgeView 是该容器的【兄弟视图】（视图树同级），不传裁切，角标完整。
//
// 定位策略：从 SBIconImageView 往上找最近的一个 UIView：masksToBounds=YES 且 bounds
// 与图标本体尺寸接近（±6pt）—— 就是原生裁切容器。只认容器、绝不动角标/widget/label。
// ====================================================================
// 给单个原生裁切容器设圆角（GPU layer + mask.path 同步）
static void dcSetClipRadius(UIView *clip) {
    CALayer *layer = clip.layer;
    CGFloat side = MIN(clip.bounds.size.width, clip.bounds.size.height);
    CGFloat rad = dcTargetCorner(clip.bounds.size);
    if (rad < 0.5 || side <= 0) return;
    if ([layer respondsToSelector:@selector(setCornerCurve:)])
        layer.cornerCurve = kCACornerCurveContinuous;
    layer.cornerRadius = rad;
    layer.masksToBounds = YES;   // 原生已开，这里确保
    // 同步 mask.path：若容器挂了 CAShapeLayer 遮罩，只写 cornerRadius 会被方形 mask 盖掉
    CALayer *m = layer.mask;
    if (m && [m isKindOfClass:[CAShapeLayer class]]) {
        CAShapeLayer *shapemask = (CAShapeLayer *)m;
        CGRect mb = m.bounds;
        if (mb.size.width > 0 && mb.size.height > 0) {
            CGFloat mr = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
            if (mr < 1) mr = 1;
            shapemask.path = [UIBezierPath bezierPathWithRoundedRect:
                              CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                   cornerRadius:mr].CGPath;
        }
    }
    if (!dcClipRoundLogged) {
        dcClipRoundLogged = YES;
        char buf[240];
        snprintf(buf, sizeof(buf),
                 "DIAG CLIPROUND 4.7.5 %s %.0fx%.0f rad=%.1f corner=%.1f",
                 object_getClassName(clip) ?: "?", side, side, rad, dcCorner);
        dcDiagLog(buf);
    }
}

static void dcRoundIconClipContainer(UIView *iconView) {
    if (!iconView || !dcEnabled || !dcCornerOn) return;
    if (![iconView isKindOfClass:[UIView class]]) return;
    if (dcIsWidgetContext(iconView)) return;
    id model = dcIconModelOfView(iconView);
    if (dcModelIsWidget(model)) return;
    @try {
        // 路径 A：向上找最近的 masks=1 容器（iconView 是 SBIconImageView 时）
        UIView *sup = iconView.superview;
        UIView *clip = nil;
        int hops = 0;
        CGFloat iw = iconView.bounds.size.width;
        CGFloat ih = iconView.bounds.size.height;
        while (sup && hops++ < 4) {
            CALayer *sl = sup.layer;
            CGFloat sw = sup.bounds.size.width;
            CGFloat sh = sup.bounds.size.height;
            if (sl.masksToBounds && sw > 0 && sh > 0 &&
                fabs(sw - iw) <= 6 && fabs(sh - ih) <= 6) {
                clip = sup; break;
            }
            sup = sup.superview;
        }
        if (clip) { dcSetClipRadius(clip); return; }

        // 路径 B：向下 BFS 扫子树找 masks=1、尺寸在图标区间(40~70pt)的容器
        // （refresh 链路传进来的是 SBIconView/SBIconImageView，容器是其子视图）
        NSMutableArray *q = [NSMutableArray arrayWithObject:iconView];
        int budget = 24;
        while (q.count && budget-- > 0) {
            UIView *v = [q objectAtIndex:0];
            [q removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            CALayer *l = v.layer;
            CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
            CGFloat s = MIN(w, h);
            if (l.masksToBounds && s >= 40 && s <= 70 && fabs(w - h) <= 6 &&
                !dcIsBadgeOrLabel(v)) {
                dcSetClipRadius(v);
            }
            for (UIView *kid in [v subviews])
                if ([kid isKindOfClass:[UIView class]]) [q addObject:kid];
        }
    } @catch (NSException *e) {}
}

// ====================================================================
// 【4.7.3 诊断 + 保险 · 异步采样】在系统自己的布局【之后】再读一次真实状态。
// 之前的 DIAG TREE 是在 hook 内打印的，打印前我们刚写完圆角 → 看到的是
// "我们希望的值"，不是"屏幕上真正生效的值"（这正是 4.7.2 判断失真的原因）。
// 这里延后 0.6s 采样：图标视图自身 layer 的 cr/masks/contents、真正的裁切容器
// 圆角（屏幕上生效的值）、渲染层 info 的 ccr；若容器圆角被系统改回原生，
// 就地再设一次（GPU 路线保险丝），并打 reassert。
// 纯读 + 一次性写回，无定时器、不轮询。
// ====================================================================
static void dcSampleIconState(void) {
    @try {
        if (!dcEnabled || !dcCornerOn) return;
        int n = 0;
        for (id iv in dcImageViews) {
            if (n >= 3) break;
            UIView *v = (UIView *)iv;
            if (![v isKindOfClass:[UIView class]]) continue;
            if (dcIsWidgetContext(v)) continue;
            CALayer *layer = v.layer;
            if (!layer) continue;
            CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
            if (side <= 0) continue;
            CGFloat target = dcTargetCorner(v.bounds.size);

            // 真正的裁切容器：向上最近的 masks=1 且尺寸与图标本体一致的祖先
            UIView *clip = nil;
            UIView *sup = v.superview;
            for (int i = 0; i < 4 && sup; i++) {
                CALayer *sl = sup.layer;
                CGFloat sw = sup.bounds.size.width, sh = sup.bounds.size.height;
                if (sl.masksToBounds && sw > 0 && sh > 0 &&
                    fabs(sw - v.bounds.size.width) <= 6 && fabs(sh - v.bounds.size.height) <= 6) {
                    clip = sup; break;
                }
                sup = sup.superview;
            }

            SBIconImageInfo info;
            memset(&info, 0, sizeof(info));
            id ivw = (id)v;
            if ([ivw respondsToSelector:@selector(iconImageInfo)]) info = [ivw iconImageInfo];

            const char *contents = "nil";
            id c = layer.contents;
            if (c) contents = [c isKindOfClass:[UIImage class]] ? "CGImage" : (object_getClassName(c) ?: "obj");
            char buf[320];
            snprintf(buf, sizeof(buf),
                     "DIAG STATE %s side=%.0f tgt=%.1f ownCR=%.1f ownMasks=%d cont=%s clipCR=%.1f infoCCR=%.1f",
                     object_getClassName(v) ?: "?", side, target,
                     layer.cornerRadius, layer.masksToBounds ? 1 : 0, contents,
                     clip ? clip.layer.cornerRadius : -1.0, info.continuousCornerRadius);
            dcDiagLog(buf);

            if (clip && target >= 0 && fabs(clip.layer.cornerRadius - target) > 0.5) {
                dcSetClipRadius(clip);
                char b2[180];
                snprintf(b2, sizeof(b2), "DIAG STATE reassert clipCR %.1f -> %.1f",
                         clip.layer.cornerRadius, target);
                dcDiagLog(b2);
            }
            n++;
        }
    } @catch (NSException *e) {}
}

static void dcRoundAppIcon(UIView *v) {
    if (!v || ![v isKindOfClass:[UIView class]]) return;
    @try {
        CALayer *layer = v.layer;
        const char *cn = object_getClassName(v) ?: "";

        // 【4.0.0 首要安全门①】角标/文字层：永不套圆角、永不 masks，
        // 根治"Sileo 角标被裁进图标内部"。
        if (dcIsBadgeOrLabel(v)) {
            dcRestoreIconLayer(layer);
            if (!dcBadgeGuardLogged) {
                dcBadgeGuardLogged = YES;
                dcDiagLog("DIAG BADGEGUARD badge/label layer kept native (no mask)");
            }
            return;
        }

        // 【4.3.0】文件夹图标本体容器：不再套任何 layer 裁切。
        // 4.2.0 在这里开 masksToBounds=1 做 side*0.18 圆角，结果角标溢出部分被裁、
        // BADGEUNCLIP 又被迫关掉 masks → 圆角与角标互斥。Snowboard 从不裁这个容器：
        // 外框形状由背景 MTMaterialView 圆角负责（dcApplyCornerTree 保留），
        // 九宫格小图标由位图烘焙负责，容器本身保持原生不裁切。
        if (dcIsFolderIconContainer(v)) {
            dcRestoreIconLayer(layer);
            return;
        }

        // 【4.0.0 根因修复】小组件识别改为 icon 模型（SBWidgetIcon），
        // 4.0.0 只查 view 类名 → widget=1 时仍走普通 App 大圆角分支 → 文字被裁。
        BOOL isWidget = dcIsWidgetContext(v) || strstr(cn, "SBWidgetIcon") || strstr(cn, "WidgetKit");
        if (isWidget) {
            // 诊断无条件打一次：下次日志必须出现此行，证明识别命中（4.0.0 从未出现）
            if (!dcWidgetCornerLogged) {
                dcWidgetCornerLogged = YES;
                char m0[220];
                snprintf(m0, sizeof(m0),
                         "DIAG WIDGETCORNER hit model=%s view=%s switch=%d",
                         object_getClassName(dcIconModelOfView(v)) ?: "?",
                         cn, dcWidgetCornerOn ? 1 : 0);
                dcDiagLog(m0);
            }
            // 关闭时（默认）彻底还原原生：不裁内容、不设圆角 —— 天气文字完整
            if (!dcEnabled || !dcCornerOn || !dcWidgetCornerOn) {
                dcRestoreIconLayer(layer);
                return;
            }
            CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
            if (side <= 0) return;
            // 开启时也只用温和圆角，且 masksToBounds=NO，内容 subview 不被裁
            CGFloat rad = MIN(dcCorner * (side / 60.0), side * 0.13);
            if (rad < 1) rad = 1;
            if ([layer respondsToSelector:@selector(setCornerCurve:)])
                layer.cornerCurve = kCACornerCurveContinuous;
            layer.masksToBounds = NO;
            if ([layer respondsToSelector:@selector(setCornerRadius:)]) layer.cornerRadius = rad;
            return;
        }

        // 【4.3.0 核心变更】App 图标本体：layer 一律还原原生（不裁切）。
        // 圆角改由位图烘焙负责（genA/genB/genC + SBIconImageView setImage:）。
        // 这根治了 4.2.0 的死结：masksToBounds=1 时角标(45,-11,26x26)被裁缺一角，
        // BADGEUNCLIP 关 masks 后图标又变回方形 —— 视图裁切与角标溢出永远二选一，
        // 烘焙进位图则两者共存：图标圆、角标完整，桌面/文件夹内/Dock 全部一致。
        dcRestoreIconLayer(layer);
        if (!dcIconCornerLogged) {
            dcIconCornerLogged = YES;
            char msg[220];
            snprintf(msg, sizeof(msg),
                     "DIAG ICONCORNER 4.7.5 layer kept native (bitmap bake) corner=%.1f scale=%.2f enabled=%d",
                     dcCorner, dcScale, dcEnabled ? 1 : 0);
            dcDiagLog(msg);
        }
    } @catch (NSException *e) {}
}

// 4.7.3：setImage: 兜底烘焙 —— DIAG-12 根因修复点。
// 4.3.0 这里写的是 `if (!model || dcModelNoRounding(model)) return`：文件夹内图标视图
// （SBIconImageView 嵌在 SBFloatyFolderView 里）沿 superview 链常取不到 icon 模型 →
// model=nil → 直接跳过烘焙，所以"文件夹里面图标不是圆形"。
// 本版改为：只有【明确识别为 widget】才跳过；取不到 model 也照样按位图尺寸烘焙。
// dcSettingImage 防重入：烘焙后的新图再次 set 时直接放行（幂等裁剪也会命中缓存）。
static BOOL dcSettingImage = NO;

// ====================================================================
// 【4.7.3 决定性修复 · 渲染层 info 入口】真正决定【屏幕上图标形状】的，不是
// layer.cornerRadius，也不是位图 alpha，而是【渲染器拿到的 iconImageInfo.
// continuousCornerRadius】——系统据此给图标裁切容器设圆角（原生 squircle）。
//
// 真机铁证（DIAG-20，4.7.2 已生效但视觉仍不变）：
//   · 偏好值已实时跟随（PREFS corner 26.9→26.8，ROUNDIMG/CACHE 全部跟着变）；
//   · 视图树里裁切容器 UIView b=59x59 cr=26.6 masks=1 —— 但那是【我们自己
//     在 hook 里写进去的值】（dump 在 dcApplyCornerTree 之后打印），系统下一次
//     布局就会按原生 ccr 改回去，屏幕上仍是原生图标形状；
//   · 组件格子（_SBIconGridWrapperView）会变 —— 因为那个 layer 系统不接管，
//     我们写什么就是什么。
//
// 4.7.2 只 hook 了【配置层】(SBIconListGridLayoutConfiguration.iconImageInfo) 与
// 【缓存层】(SBHIconImageCache.iconImageInfo)，而渲染层那条路（图标视图自己的
// iconImageInfo）没接管 → 渲染器拿到的还是原生 ccr → 系统永远用原生圆角。
// 本版把渲染层入口一并接管：只改 continuousCornerRadius，绝不动 size。
// ====================================================================
static BOOL dcInViewInfoHook = NO;

static SBIconImageInfo dcInfoWithCorner(UIView *v, SBIconImageInfo info) {
    if (!dcEnabled || !dcCornerOn) return info;
    if (dcInViewInfoHook) return info;          // 重入保护
    if (!dcInfoValid(info)) return info;
    dcInViewInfoHook = YES;
    @try {
        if (!dcIsWidgetContext(v)) {            // widget 保持原生
            CGFloat r = dcTargetCorner(info.size);
            if (r >= 0) info.continuousCornerRadius = r;
        }
    } @catch (NSException *e) {}
    dcInViewInfoHook = NO;
    return info;
}

%hook SBIconImageView

// 【4.7.3】渲染层 info 入口：系统据此给图标裁切容器设圆角（真正决定屏幕形状的来源）
- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo info = %orig;
    return dcInfoWithCorner((UIView *)self, info);
}

- (void)setImage:(id)image {
    if (dcSettingImage || !image || ![image isKindOfClass:[UIImage class]]) { %orig; return; }
    if (!dcEnabled || !dcCornerOn) { %orig; return; }
    // widget 保持系统原生：view 链或 model 任一识别为 widget 就跳过
    if (dcIsWidgetContext((UIView *)self)) { %orig; return; }
    id model = dcIconModelOfView((UIView *)self);
    if (dcModelIsWidget(model)) { %orig; return; }
    // 4.7.3【方向根治】把系统传入的原始图（方向确定正立）绑到 layer，供显示层烘焙
    // 用作唯一源。绝不从 layer.contents 读 CGImage 再烘焙 —— contents 的 CGImage
    // 方向语义与 setImage: 的 UIImage 相反，再翻一次 CTM 就倒立（DIAG-15 根因）。
    // 若系统二次 setImage: 传入的是我们已烘焙的图，先经 dcPristineMap 回溯到未裁原图，
    // 保证保存的永远是"干净原图"，杜绝任何二次翻转。
    UIImage *pristine = image;
    if (dcPristineMap) {
        UIImage *orig = [dcPristineMap objectForKey:image];
        if ([orig isKindOfClass:[UIImage class]]) pristine = orig;
    }
    objc_setAssociatedObject(((UIView *)self).layer, &dcContentsOrigImgKey, pristine, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 4.7.3：同时存到 view 本体 —— 系统替换 layer 时 layer 关联会丢，view 关联仍在，
    // 确保 dcBakeContentsLayer 永远能取到正立原图（根治 src=contents 污染/倒立）。
    objc_setAssociatedObject((UIView *)self, &dcContentsOrigImgKey, pristine, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 关键：model=nil（文件夹内图标）不再跳过，传 nil 让 dcRoundImageResult 走普通位图烘焙
    UIImage *rounded = dcRoundImageResult(image, model, "setimg");
    if (rounded == image) { %orig; return; }
    dcSettingImage = YES;
    %orig(rounded);
    dcSettingImage = NO;
    // 4.7.3：系统 setImage: 之后可能用 crossfade 把方图覆盖回 contents，
    // 这里在最终显示层再烘焙一次写回（幂等），确保屏幕上是圆角图。
    dcBakeContentsLayer((UIView *)self);
    // 4.7.3【决定性方案】给原生裁切容器设圆角——这才是真正裁图标方形的层，
    // GPU 实时跟随滑块、不受 contents 私有类型/crossfade 覆盖影响。
    dcRoundIconClipContainer((UIView *)self);
}

- (id)initWithFrame:(CGRect)frame {
    id inst = %orig;
    if (inst && dcImageViews) [dcImageViews addObject:inst];
    return inst;
}

- (void)clearCachedImages {
    %orig;
    // 4.0.0：清缓存刷新后立即重套图标本体圆角（偏好变更链路必经此处）
    dcRoundAppIcon((UIView *)self);
    // 4.7.3：清缓存后 contents 会被换成原始方图，立即重烘焙写回
    dcBakeContentsLayer((UIView *)self);
    dcRoundIconClipContainer((UIView *)self);
}
- (void)updateImageAnimated:(BOOL)animated {
    %orig;
    dcRoundAppIcon((UIView *)self);
    dcBakeContentsLayer((UIView *)self);
    dcRoundIconClipContainer((UIView *)self);
}

// 4.0.0：图标本体布局/尺寸变化时把连续圆角写到 layer（桌面+文件夹内+Dock 全覆盖）
- (void)layoutSubviews {
    %orig;
    dcRoundAppIcon((UIView *)self);
    dcBakeContentsLayer((UIView *)self);
    dcRoundIconClipContainer((UIView *)self);
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    dcRoundAppIcon((UIView *)self);
    dcBakeContentsLayer((UIView *)self);
    dcRoundIconClipContainer((UIView *)self);
}
- (void)setFrame:(CGRect)frame {
    %orig;
    dcRoundAppIcon((UIView *)self);
    dcBakeContentsLayer((UIView *)self);
    dcRoundIconClipContainer((UIView *)self);
}

%end

// ====================================================================
// 【4.7.5 决定性补丁 · 交叉淡入视图的圆角遮罩接管】
// DIAG-16 视图树铁证：
//   SBIconImageCrossfadeView → UIView(masks=1, 60x60) → SBIconImageView(contents=私有)
//
// 桌面 App 图标真正的"方形裁切者"是 crossfade 里那个 masks=1 的子容器；
// 系统每次 _updateCornerMask / prepareGeometry 都按【原生 ccr】重算并写回它的圆角，
// 我们在别处（setImage:/layoutSubviews/refresh）写进去的值下一次布局就被抹掉 ——
// 这就是 4.7.1~4.7.3 图标始终不跟随滑块的根因（组件格子能变，是因为系统不管它）。
//
// 这里接管这两个方法：%orig 之后立刻把我们的目标圆角写回去，
// 系统算它的、我们写我们的，最终落地的一定是我们的值。
// 4.7.5 同步接管渲染层 iconImageInfo（让系统自己就按我们的 ccr 算圆角）。
// ====================================================================
static int dcCrossfadeReassertCount = 0;

// 图标本体（SBIconImageView）自己的 layer 往往也在按【原生 ccr】裁切那张
// squircle 位图 —— 4.3.0 起 dcRoundAppIcon 刻意把它"还原原生"（为的是不裁角标），
// 于是外层容器再圆也没用：画面被内层原生圆角切回原样，滑块永远看不见。
// 这里单独接管本体 layer：只在它自己开着裁切（masks=1 / 挂 CAShapeLayer 遮罩）时动，
// 且本体里没有角标/文字子层时才套 masks —— 角标绝不裁。
static void dcReassertArtworkLayer(UIView *art) {
    if (!art || ![art isKindOfClass:[UIView class]]) return;
    CALayer *l = art.layer;
    if (!l) return;
    BOOL managed = l.masksToBounds ||
                   (l.mask && [l.mask isKindOfClass:[CAShapeLayer class]]);
    if (!managed) return;                        // 它本来就不裁，别多管
    BOOL hasBadge = NO;
    @try {
        for (UIView *kid in [art subviews]) {
            if (![kid isKindOfClass:[UIView class]]) continue;
            const char *kn = object_getClassName(kid) ?: "";
            if (strstr(kn, "Badge") || strstr(kn, "Legibility") ||
                strstr(kn, "_UILegibility") || strstr(kn, "Notification")) {
                hasBadge = YES; break;
            }
        }
    } @catch (NSException *e) {}
    if (hasBadge) return;                        // 有角标就不碰本体层
    CGFloat rad = dcTargetCorner(art.bounds.size);
    if (rad < 0.5) return;
    if (fabs(l.cornerRadius - rad) < 0.2) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];        // 只让我们的写入立即生效，不影响系统动画
    dcSetIconLayerRadius(l, rad);                 // 只写 cornerRadius + mask.path，不动 masksToBounds
    [CATransaction commit];
    if (dcCrossfadeReassertCount < 8) {
        dcCrossfadeReassertCount++;
        char buf[220];
        snprintf(buf, sizeof(buf), "DIAG XFMASK 4.7.5 artwork=%s rad=%.1f target=%.1f corner=%.1f",
                 object_getClassName(art) ?: "?", l.cornerRadius, rad, dcCorner);
        dcDiagLog(buf);
    }
}

static void dcReassertCrossfadeClip(UIView *cf) {
    if (!cf || !dcEnabled || !dcCornerOn) return;
    if (![cf isKindOfClass:[UIView class]]) return;
    if (dcIsWidgetContext(cf)) return;                 // widget 保持系统原生
    id model = dcIconModelOfView(cf);
    const char *mn = object_getClassName(model) ?: "";
    if (strstr(mn, "Folder")) return;                  // 文件夹外框由 MTMaterialView 负责
    @try {
        UIView *clip = nil;
        UIView *art = nil;
        // ① 精确命中：crossfade 里承载 SBIconImageView 的那一层容器（DIAG-16 的 UIView）
        for (UIView *kid in [cf subviews]) {
            if (![kid isKindOfClass:[UIView class]]) continue;
            for (UIView *g in [kid subviews]) {
                if ([g isKindOfClass:NSClassFromString(@"SBIconImageView")]) {
                    clip = kid; art = g; break;
                }
            }
            if (clip) break;
        }
        // ② 兜底：直接子层里 masks=1 且近似正方形的（系统自己管的裁切容器）
        if (!clip) {
            for (UIView *kid in [cf subviews]) {
                CALayer *kl = kid.layer;
                if (!kl || !kl.masksToBounds) continue;
                CGFloat w = kid.bounds.size.width, h = kid.bounds.size.height;
                if (w > 0 && h > 0 && fabs(w - h) <= 6 && MIN(w, h) >= 20) { clip = kid; break; }
            }
        }
        if (clip) {
            CALayer *cl = clip.layer;
            // 只有系统自己在管这个遮罩（masks=1 或挂了 CAShapeLayer）才接管，
            // 否则不动 —— 绝不误伤角标层。
            BOOL managed = cl.masksToBounds ||
                           (cl.mask && [cl.mask isKindOfClass:[CAShapeLayer class]]);
            if (managed) {
                CGFloat rad = dcTargetCorner(clip.bounds.size);
                if (rad >= 0.5 && fabs(cl.cornerRadius - rad) >= 0.2) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    dcSetClipRadius(clip);
                    [CATransaction commit];
                    if (dcCrossfadeReassertCount < 8) {
                        dcCrossfadeReassertCount++;
                        char buf[220];
                        snprintf(buf, sizeof(buf), "DIAG XFMASK 4.7.5 clip=%s rad=%.1f target=%.1f corner=%.1f",
                                 object_getClassName(clip) ?: "?", cl.cornerRadius, rad, dcCorner);
                        dcDiagLog(buf);
                    }
                }
            }
        }
        // 本体 layer 也要一起接管（内层原生圆角会把外层圆角效果切掉）
        if (art) dcReassertArtworkLayer(art);
    } @catch (NSException *e) {}
}

// ====================================================================
// 【4.0.0 分层精准修 —— DIAG-9 日志铁证驱动】
//  DIAG-9 铁证（3.9.0 会话段 1622-2113 行）：
//   ① widget=0→1→1（2070/2078/2086 行）偏好确实写入，但全文 0 条 DIAG WIDGETCORNER
//      —— 3.9.0 的 widget 逻辑只挂在 SBIconImageView 的五个布局回调里，真机小组件本体
//         不走这些回调（内容由远程视图渲染），识别分支永远没机会执行。
//   ② SBIconBadgeView b=26x26 cr=0 masks=0（1754/1837/1969 行）真实存在，但全文 0 条
//      DIAG BADGEGUARD —— 3.9.0 只查 SBIconImageView 的【祖先链】，角标是它的【兄弟视图】
//      (同为 SBIconView 子视图)，祖先链命中不了；且 3.9.0 从未 hook 角标视图本身。
//   ③ _SBIconGridWrapperView b=45x45 cr=0 masks=0 contents=__NSCFType（1757/1990 行）
//      是桌面文件夹图标里的九宫格【合成位图容器】，白名单明确 GridWrapper→NO，从不套圆角。
//  本版把三处修复落到【真机日志确认存在的类】上，不再依赖脆弱的模型名猜测：
//    · 全类名扫描 DIAG SCAN：一次性打印桌面所有视图类名 + icon 模型类名，下次日志一锤定音。
//    · widget：hook SBIconView（所有桌面图标/小组件的共同容器），按 icon 模型 + 类名识别，
//      无条件打 DIAG WIDGETCORNER；关闭时还原、开启时温和圆角且不裁内容。
//    · 角标：hook SBIconBadgeView 本身，保护 layer 不被裁，打 DIAG BADGEGUARD。
//    · 九宫格：hook _SBIconGridWrapperView，外框做连续圆角，打 DIAG GRIDCORNER。
//  铁律不变：纯 Objective-C 方法级 hook，零外部依赖，无 timer，不自动 respring。
// ====================================================================

// 全类名扫描：一次性把桌面所有视图类名 + icon 模型类名写进诊断日志。
// 目的：3.9.0 反复靠猜类名失败，本版用真机数据直接确定 widget/badge/grid 的真实类名。
static BOOL dcScanLogged = NO;
static void dcDiagScanAllClasses(void) {
    if (dcScanLogged) return;
    dcScanLogged = YES;
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        id rootFolder = (mgr && [mgr respondsToSelector:@selector(rootFolderController)]) ? [mgr rootFolderController] : nil;
        NSMutableSet *seen = [NSMutableSet set];
        int budget = 70;
        NSUInteger lc = (rootFolder && [rootFolder respondsToSelector:@selector(iconListViewCount)])
            ? MIN([rootFolder iconListViewCount], 12) : 0;
        for (NSUInteger i = 0; i < lc && budget > 0; i++) {
            id lv = [rootFolder iconListViewAtIndex:i];
            if (!lv || ![lv respondsToSelector:@selector(subviews)]) continue;
            NSMutableArray *q = [NSMutableArray arrayWithArray:[lv subviews]];
            while (q.count && budget > 0) {
                UIView *x = [q objectAtIndex:0];
                [q removeObjectAtIndex:0];
                if (![x isKindOfClass:[UIView class]]) continue;
                const char *cn = object_getClassName(x) ?: "?";
                const char *mn = "?";
                if ([x respondsToSelector:@selector(icon)]) {
                    @try {
                        id m = [(id)x icon];
                        if (m) mn = object_getClassName(m) ?: "?";
                    } @catch (NSException *e) {}
                }
                NSString *sig = [NSString stringWithFormat:@"%s|%s", cn, mn];
                if (![seen containsObject:sig]) {
                    [seen addObject:sig];
                    char buf[260];
                    snprintf(buf, sizeof(buf), "DIAG SCAN view=%s model=%s", cn, mn);
                    dcDiagLog(buf);
                    budget--;
                }
                for (UIView *s in [x subviews]) {
                    if ([s isKindOfClass:[UIView class]]) [q addObject:s];
                }
            }
        }
        dcDiagLog("DIAG SCAN done");
    } @catch (NSException *e) {
        dcDiagLog("DIAG SCAN exception");
    }
}

// ---- widget：hook SBIconView（桌面图标与小组件的共同容器），把圆角控制落到正确层 ----
static BOOL dcWidgetViewLogged = NO;
static void dcHandleWidgetView(UIView *v) {
    if (!v || ![v isKindOfClass:[UIView class]]) return;
    @try {
        id icon = nil;
        if ([v respondsToSelector:@selector(icon)]) icon = [(id)v icon];
        const char *icn = icon ? (object_getClassName(icon) ?: "") : "";
        const char *cn = object_getClassName(v) ?: "";
        BOOL isWidget = icon && (strstr(icn, "Widget") || strstr(icn, "widget") || strstr(icn, "WIDGET"));
        if (!isWidget) {
            // 视图类名兜底（祖先链两跳）
            UIView *cur = v;
            for (int i = 0; i < 3 && cur; i++) {
                const char *c = object_getClassName(cur) ?: "";
                if (strstr(c, "Widget") || strstr(c, "widget") || strstr(c, "WIDGET")) { isWidget = YES; break; }
                cur = cur.superview;
            }
        }
        if (!dcWidgetViewLogged && isWidget) {
            dcWidgetViewLogged = YES;
            char buf[260];
            snprintf(buf, sizeof(buf), "DIAG WIDGETCORNER view=%s model=%s switch=%d",
                     cn, icn, dcWidgetCornerOn ? 1 : 0);
            dcDiagLog(buf);
        }
        if (!isWidget) return;

        // 遍历小组件子树，只处理【背景层】（MTMaterialView / 名字含 Background/Container/
        // Material 的视图）—— 这些是系统画圆角卡片的地方。文字/图片内容层一律不碰，
        // 从根本上杜绝"圆角把文字/内容裁掉"。
        NSMutableArray *queue = [NSMutableArray arrayWithObject:v];
        int budget = 40;
        while (queue.count && budget-- > 0) {
            UIView *x = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![x isKindOfClass:[UIView class]]) continue;
            const char *xc = object_getClassName(x) ?: "";
            BOOL isBg = strstr(xc, "MTMaterialView") || strstr(xc, "Material") ||
                        strstr(xc, "Background") || strstr(xc, "Container") ||
                        strstr(xc, "Platter") || strstr(xc, "Chrome");
            if (isBg) {
                CALayer *l = x.layer;
                @try {
                    if (!dcEnabled || !dcWidgetCornerOn || !dcCornerOn) {
                        // 关闭：还原原生方形，不裁内容（用户要的"关掉widget圆角"）
                        l.masksToBounds = NO;
                        if ([l respondsToSelector:@selector(setCornerRadius:)]) l.cornerRadius = 0;
                    } else {
                        // 开启：温和连续圆角，masks=NO，绝不裁内容
                        CGFloat side = MIN(x.bounds.size.width, x.bounds.size.height);
                        if (side > 0) {
                            CGFloat rad = MIN(dcCorner * (side / 60.0), side * 0.13);
                            if (rad < 1) rad = 1;
                            if ([l respondsToSelector:@selector(setCornerCurve:)])
                                l.cornerCurve = kCACornerCurveContinuous;
                            l.masksToBounds = NO;
                            if ([l respondsToSelector:@selector(setCornerRadius:)]) l.cornerRadius = rad;
                        }
                    }
                } @catch (NSException *e) {}
            }
            for (UIView *s in [x subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

%hook SBIconView
// 【4.7.3】渲染层 info 入口（同 SBIconImageView）：系统据此给图标裁切容器设圆角
- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo info = %orig;
    return dcInfoWithCorner((UIView *)self, info);
}
- (void)layoutSubviews {
    %orig;
    dcHandleWidgetView((UIView *)self);
}
- (void)setFrame:(CGRect)frame {
    %orig;
    dcHandleWidgetView((UIView *)self);
}
%end

// ---- 角标：hook SBIconBadgeView 本身，解除父视图裁切 + 防裁切 + 位置兜底 ----
// DIAG(3) 4.1.0 铁证（2753 行）：
//   BADGEGUARD frame=42,-11,29x26 superview=SBFolderIconImageView sb=60x60 smasks=1
//   且全文 0 条 BADGEMOVE —— 角标位置 (42,-11) 本来就在右上角外缘，移动判定没触发是对的。
//   真正根因是 smasks=1：父视图 60x60 开着裁切，把溢出边界的角标右上角切掉 →
//   视觉上「角标缺一角 / 陷进图标里」。该裁切是系统原生的（DIAG-10 4.0.0 也在），
//   不是我们的代码设的（dcIsFolderVisual 白名单明确不碰图标容器）；内层
//   MTMaterialView cr=27 masks=1（2835 行）才是圆角来源，关容器裁切不丢圆角。
// 4.2.0：① 角标溢出【图标容器类父视图】边界时关掉该父视图 masksToBounds（DIAG BADGEUNCLIP）；
//        ② 角标 layer 永远 masks=NO/cr=0；
//        ③ 诊断打前 4 个角标（覆盖桌面 app 角标 + 文件夹角标两种）；
//        ④ 位置兜底收敛为「深陷图标中心才移动」，避免误伤已在外缘的角标。
static BOOL dcBadgeFixing = NO;
static int  dcBadgeLogCount = 0;
static void dcHandleBadge(UIView *v) {
    if (!v || ![v isKindOfClass:[UIView class]]) return;
    @try {
        CALayer *l = v.layer;
        l.masksToBounds = NO;
        if ([l respondsToSelector:@selector(setCornerRadius:)]) l.cornerRadius = 0;

        UIView *sv = v.superview;
        CGRect f = v.frame;
        if (!sv || sv.bounds.size.width < 20 || f.size.width < 1) return;

        // 诊断：打前 4 个角标，覆盖桌面 app 角标与文件夹角标两类宿主
        if (dcBadgeLogCount < 4) {
            dcBadgeLogCount++;
            char buf[320];
            snprintf(buf, sizeof(buf),
                     "DIAG BADGEGUARD frame=%.0f,%.0f,%.0fx%.0f superview=%s sb=%.0fx%.0f smasks=%d",
                     f.origin.x, f.origin.y, f.size.width, f.size.height,
                     object_getClassName(sv) ?: "?",
                     sv.bounds.size.width, sv.bounds.size.height,
                     sv.layer.masksToBounds ? 1 : 0);
            dcDiagLog(buf);
        }

        // 4.3.0：删除 BADGEUNCLIP 宿主解除裁切逻辑 —— 圆角已改为位图烘焙，
        // 图标/文件夹容器 layer 不再被我们开 masksToBounds，宿主天然不裁角标，
        // "角标对了图标就方"的互斥从根上消失。这里只保留角标自身 layer 的保护
        // （绝不给角标套圆角/裁切）与深陷兜底。

        if (dcBadgeFixing) return;
        // 位置兜底：仅当角标深陷图标中心（横纵都明显内缩）才移到右上角外缘。
        BOOL deepInside = (f.origin.x > f.size.width) && (f.origin.y > f.size.height * 0.5);
        if (deepInside) {
            CGFloat nx = sv.bounds.size.width - f.size.width + 10;
            CGFloat ny = -6;
            CGRect nf = CGRectMake(nx, ny, f.size.width, f.size.height);
            if (!CGRectEqualToRect(nf, f)) {
                dcBadgeFixing = YES;
                [v setFrame:nf];
                dcBadgeFixing = NO;
                char buf[260];
                snprintf(buf, sizeof(buf),
                         "DIAG BADGEMOVE from=%.0f,%.0f to=%.0f,%.0f super=%s",
                         f.origin.x, f.origin.y, nx, ny,
                         object_getClassName(sv) ?: "?");
                dcDiagLog(buf);
            }
        }
    } @catch (NSException *e) {}
}

%hook SBIconBadgeView
- (void)layoutSubviews {
    %orig;
    dcHandleBadge((UIView *)self);
}
- (void)setFrame:(CGRect)frame {
    %orig;
    dcHandleBadge((UIView *)self);
}
%end

// ---- 九宫格：hook _SBIconGridWrapperView（桌面文件夹图标的合成位图容器）----
static BOOL dcGridLogged = NO;
static void dcHandleGridWrapper(UIView *v) {
    if (!v || ![v isKindOfClass:[UIView class]]) return;
    @try {
        if (!dcGridLogged) {
            dcGridLogged = YES;
            char buf[240];
            CGFloat s0 = MIN(v.bounds.size.width, v.bounds.size.height);
            // 4.1.0：改打【实际应用的圆角 rad=side*0.16】，不再打配置值 dcCorner，
            // 避免日志显示 corner=26.8、实际 layer cr=7.2 的误判。
            snprintf(buf, sizeof(buf), "DIAG GRIDCORNER bounds=%.0fx%.0f applied=%.1f cfg=%.1f enabled=%d",
                     v.bounds.size.width, v.bounds.size.height,
                     (s0 > 0 ? s0 * 0.16 : 0.0), dcCorner, dcEnabled ? 1 : 0);
            dcDiagLog(buf);
        }
        if (!dcEnabled || !dcCornerOn) {
            dcRestoreIconLayer(v.layer);
            return;
        }
        CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
        if (side <= 0) return;
        // 合成位图只能裁【整张外框】成圆角；内部九格画在位图里，GPU layer 圆角无法逐格改写。
        // 用温和外框圆角（side*0.16）+ 同步 mask.path，至少让九宫格预览外框与图标风格一致。
        CGFloat rad = side * 0.16;
        if ([v.layer respondsToSelector:@selector(setCornerCurve:)])
            v.layer.cornerCurve = kCACornerCurveContinuous;
        v.layer.masksToBounds = YES;
        dcSetIconLayerRadius(v.layer, rad);
    } @catch (NSException *e) {}
}

@interface _SBIconGridWrapperView : UIView
@end
%hook _SBIconGridWrapperView
- (void)layoutSubviews {
    %orig;
    dcHandleGridWrapper((UIView *)self);
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    dcHandleGridWrapper((UIView *)self);
}
%end

// ---- 把新 imageInfo 应用到主屏幕 SBIconView（真正改变桌面图标大小/圆角）----
static void dcApplyHomeIcons(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        id rootCfg = dcRootConfigFromProvider();
        if (!mgr || !rootCfg || ![rootCfg respondsToSelector:@selector(iconImageInfo)]) return;
        SBIconImageInfo info = [rootCfg iconImageInfo];   // getter hook 已返回目标值
        if (!dcInfoValid(info)) return;

        // 【2.6.0 关键修复】SpringBoard 布局时直接读 config 内部状态，绕过 getter hook。
        // 必须把缩放后的 info 用写保护写回 config，桌面图标才会真正改变尺寸/圆角。
        // dcWritingInfo=YES 让 setIconImageInfo: hook 不把缩放值误存为新的 native 基准。
        if ([rootCfg respondsToSelector:@selector(setIconImageInfo:)]) {
            dcWritingInfo = YES;
            [rootCfg setIconImageInfo:info];
            dcWritingInfo = NO;
        }
        // grid size class 也写回（iOS15 主屏幕按 size class 取 info）
        for (NSUInteger cls = 0; cls < 4; cls++) {
            @try {
                SBIconImageInfo cinfo = [rootCfg respondsToSelector:@selector(iconImageInfoForGridSizeClass:)]
                    ? [rootCfg iconImageInfoForGridSizeClass:cls] : info;
                if (dcInfoValid(cinfo) &&
                    [rootCfg respondsToSelector:@selector(setIconImageInfo:forGridSizeClass:)]) {
                    dcWritingInfo = YES;
                    [rootCfg setIconImageInfo:cinfo forGridSizeClass:cls];
                    dcWritingInfo = NO;
                }
            } @catch (NSException *e) {}
        }

        Class appIconCls = objc_getClass("SBApplicationIcon");
        Class iconViewCls = objc_getClass("SBIconView");
        if (!appIconCls || !iconViewCls) return;

        id rootFolder = [mgr respondsToSelector:@selector(rootFolderController)] ? [mgr rootFolderController] : nil;
        if (!rootFolder || ![rootFolder respondsToSelector:@selector(iconListViewCount)] ||
            ![rootFolder respondsToSelector:@selector(iconListViewAtIndex:)]) {
            dcLog("DesktopCustom 4.7.5 apply: no rootFolderController");
            return;
        }
        NSUInteger count = MIN([rootFolder iconListViewCount], 64);
        NSUInteger applied = 0;
        for (NSUInteger i = 0; i < count; i++) {
            id listView = [rootFolder iconListViewAtIndex:i];
            if (!listView || ![listView respondsToSelector:@selector(subviews)]) continue;
            for (id v in [listView subviews]) {
                if (![v isKindOfClass:iconViewCls]) continue;
                id icon = [v respondsToSelector:@selector(icon)] ? [v icon] : nil;
                if (!icon || ![icon isKindOfClass:appIconCls]) continue;
                @try {
                    if ([v respondsToSelector:@selector(setIconImageInfo:)]) [v setIconImageInfo:info];
                    if ([v respondsToSelector:@selector(_updateAfterManualIconImageInfoChangeInvalidatingLayout:)])
                        [v _updateAfterManualIconImageInfoChangeInvalidatingLayout:YES];
                    applied++;
                } @catch (NSException *e) {}
            }
        }
        // Dock 配置写回：通过 layoutForIconLocation:@"SBIconLocationDock" 取 dock config
        id provider = nil;
        if ([mgr respondsToSelector:@selector(listLayoutProvider)]) provider = [mgr listLayoutProvider];
        if (provider && [provider respondsToSelector:@selector(layoutForIconLocation:)]) {
            @try {
                id dlayout = [provider layoutForIconLocation:@"SBIconLocationDock"];
                id dcfg = (dlayout && [dlayout respondsToSelector:@selector(layoutConfiguration)])
                    ? [dlayout layoutConfiguration] : nil;
                if (dcfg && [dcfg respondsToSelector:@selector(iconImageInfo)]) {
                    SBIconImageInfo dinfo = [dcfg iconImageInfo];
                    if (dcInfoValid(dinfo) && [dcfg respondsToSelector:@selector(setIconImageInfo:)]) {
                        dcWritingInfo = YES;
                        [dcfg setIconImageInfo:dinfo];
                        dcWritingInfo = NO;
                    }
                }
            } @catch (NSException *e) {}
        }
        // Dock 图标同步
        id dock = [mgr respondsToSelector:@selector(dockListView)] ? [mgr dockListView] : nil;
        if (dock && [dock respondsToSelector:@selector(subviews)]) {
            for (id v in [dock subviews]) {
                if (![v isKindOfClass:iconViewCls]) continue;
                id icon = [v respondsToSelector:@selector(icon)] ? [v icon] : nil;
                if (!icon || ![icon isKindOfClass:appIconCls]) continue;
                @try {
                    if ([v respondsToSelector:@selector(setIconImageInfo:)]) [v setIconImageInfo:info];
                    if ([v respondsToSelector:@selector(_updateAfterManualIconImageInfoChangeInvalidatingLayout:)])
                        [v _updateAfterManualIconImageInfoChangeInvalidatingLayout:YES];
                } @catch (NSException *e) {}
            }
        }
        // 【4.0.0 核心修复 · 对齐 SnowBoard force_manager_relayout】
        // 只写 config + 单个 SBIconView 的 imageInfo 不够：SpringBoard 的图标
        // 占位网格不会重算，桌面图标尺寸看起来纹丝不动。SnowBoard 写完必调
        // 下面三件套强制整棵图标树重排，这才是"大小立即生效"的关键一步。
        @try {
            if ([mgr respondsToSelector:@selector(setNeedsRelayout:)])
                [mgr setNeedsRelayout:YES];
            if ([mgr respondsToSelector:@selector(relayout)])
                [mgr relayout];
            if ([mgr respondsToSelector:@selector(layoutIconListsWithAnimationType:forceRelayout:)])
                [mgr layoutIconListsWithAnimationType:0 forceRelayout:YES];
        } @catch (NSException *e) {}
        // 4.0.0：直接报告图标本体/文件夹背景的目标圆角半径，拖动滑块时可在日志
        // 一眼看出数值变化（旧版图标本体被 side*0.42 锁死 25.2，拖滑块纹丝不动）。
        CGFloat iconR = dcCorner * dcScale;
        if (iconR > 60.0 * 0.48) iconR = 60.0 * 0.48;
        if (iconR < 0) iconR = 0;
        CGFloat bgR = dcCorner * 2.9 * dcScale;
        if (bgR < 12) bgR = 12;
        if (bgR > 288.0 * 0.42) bgR = 288.0 * 0.42;
        char buf[240];
        snprintf(buf, sizeof(buf), "DesktopCustom 4.7.5 apply applied=%lu scale=%.2f corner=%.1f sizeOn=%d cornerOn=%d iconR=%.1f bgR=%.1f",
                 (unsigned long)applied, dcScale, dcCorner, dcSizeOn ? 1 : 0, dcCornerOn ? 1 : 0, iconR, bgR);
        dcLog(buf);
        dcDiagLog(buf);
    } @catch (NSException *e) {
        dcLog("DesktopCustom 4.7.5 apply exception");
    }
}

static void dcPurgeCaches(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        id ctrl = (icCls && [icCls respondsToSelector:@selector(sharedInstance)]) ? [icCls sharedInstance] : nil;
        id mgr = (ctrl && [ctrl respondsToSelector:@selector(iconManager)]) ? [ctrl iconManager] : nil;
        if (mgr && [mgr respondsToSelector:@selector(iconImageCache)]) {
            id cache = [mgr iconImageCache];
            if (cache && [cache respondsToSelector:@selector(purgeAllCachedImages)])
                [cache purgeAllCachedImages];
        }
        if (dcImageViews) {
            for (id iv in dcImageViews) {
                @try {
                    if ([iv respondsToSelector:@selector(clearCachedImages)]) [iv clearCachedImages];
                    if ([iv respondsToSelector:@selector(clearIconImageInfo)]) [iv clearIconImageInfo];
                    if ([iv respondsToSelector:@selector(updateImageAnimated:)]) [iv updateImageAnimated:NO];
                } @catch (NSException *e) {}
            }
        }
    } @catch (NSException *e) {}
}

// ---- 文件夹【外框】圆角：continuous 曲线 + 按 bounds 实时算 ----
// 2.7.0 根因修复：原生"方形"不是 layer.cornerRadius，而是 CAShapeLayer 的 mask.path。
// 只设 layer.cornerRadius 时 mask 仍然是方形 → 视觉上还是直角。这里同时把 mask.path
// 换成按当前 bounds 算出的圆角路径（GPU 矢量，非图片烘焙），layer 本身也设 continuous。
static CGFloat dcFolderRadius(CGRect b) {
    CGFloat side = MIN(b.size.width, b.size.height);
    if (side <= 0) return 0;
    // 4.0.0 分级半径（修复"拖动没变化"）：
    // 旧版所有层统一 rad=dcCorner*2.9 再 clamp 到 side*0.42。60pt 图标本体
    // side*0.42=25.2，滑块从 13 拖到 30 全被卡死在 25.2 → 图标圆角纹丝不动。
    // 现按层尺度分两档：
    //  - 大背景（side>=150）：保留已认可的观感量级 dcCorner*2.9*scale；
    //  - 图标本体（side<150）：圆角直通滑块 dcCorner*scale，仅按 side*0.48 上限，
    //    这样桌面文件夹图标的圆角随手拖动，开合动画全程与背景同为圆角。
    // 【4.0.0 圆角阶跃根治 —— DIAG-5 日志实证】
    // 4.0.0 的两档公式在文件夹开合动画中途会产生可见"跳变/割裂"：
    //   同一个图层（MTMaterialView/ClipView）bounds 短边在动画里从 60px 连续放大到
    //   288px，跨过 side=150 那一帧，半径从 `dcCorner*scale`（corner=13 → 13）
    //   突然跳到 `dcCorner*2.9*scale`（→37.7）。这就是用户说的"还有 bug"。
    // 3.0 丝滑版用的是连续公式 min(corner*2.9, side*0.42)，全程平滑。
    // 4.0.0 兼得两者：端值与 3.4 完全一致（小图标=corner*scale、大背景=corner*2.9*scale，
    // 保住用户已看到的改善），中间用短边做【连续线性插值】，动画全程无阶跃。
    //   side<=60  → rSmall = dcCorner*scale          （桌面文件夹图标本体）
    //   side>=288 → rLarge = dcCorner*2.9*scale      （展开后的文件夹背景）
    //   60<side<288 → 线性插值 rSmall→rLarge         （开合动画中的中间帧）
    CGFloat rSmall = dcCorner * dcScale;
    if (rSmall < 0) rSmall = 0;
    if (rSmall > 60.0 * 0.5) rSmall = 60.0 * 0.5;
    CGFloat rLarge = dcCorner * 2.9 * dcScale;
    if (rLarge < 12) rLarge = 12;
    if (rLarge > 288.0 * 0.42) rLarge = 288.0 * 0.42;
    if (side <= 60.0) return rSmall;
    if (side >= 288.0) return rLarge;
    CGFloat t = (side - 60.0) / (288.0 - 60.0);   // 0→1 连续
    return rSmall + (rLarge - rSmall) * t;
}

static void dcRoundOneLayer(CALayer *layer, CGRect bounds) {
    if (!layer) return;
    @try {
        // 4.0.0：撤掉 3.1 的"短边<150 一律跳过"门槛 —— 它把桌面文件夹图标本体
        // （SBFolderIconImageView / 60x60 毛玻璃）打回方角，正是圆↔方切换元凶。
        // 现在由 dcIsFolderVisual 精确白名单决定"改谁"，由分级 dcFolderRadius 决定
        // "改多大"；缺角问题改由排除 SBFloatyFolderScrollView 解决（见下方注释）。
        CGFloat rad = dcFolderRadius(bounds);
        if (rad <= 0) return;
        // 4.0.0：撤掉 3.3 的 removeAnimationForKey/setDisableActions。
        // DIAG(1) 铁证 animKeys=0 pres=-1.0 —— 系统根本没在 layer 上挂圆角动画，
        // 3.3 的"动画抢写"诊断是错的；setDisableActions 反而压制了系统隐式缩放动画，
        // 让用户觉得"动画没变"。回归 3.0（唯一被确认丝滑）的纯净写法。
        if ([layer respondsToSelector:@selector(setCornerCurve:)])
            layer.cornerCurve = kCACornerCurveContinuous;
        layer.masksToBounds = YES;
        layer.cornerRadius = rad;

        // 关键：系统用 mask.path 画遮罩时，覆盖为圆角
        CALayer *m = layer.mask;
        if (m && [m isKindOfClass:[CAShapeLayer class]]) {
            CAShapeLayer *sl = (CAShapeLayer *)m;
            CGRect mb = m.bounds;
            if (mb.size.width > 0 && mb.size.height > 0) {
                CGFloat mrad = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                if (mrad < 1) mrad = 1;
                UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:
                                   CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                                cornerRadius:mrad];
                sl.path = p.CGPath;
            }
        }
    } @catch (NSException *e) {}
}

// 4.0.0 白名单重构 —— 同时满足"动画全程圆角"与"不缺角"：
// 3.0 唯一被用户确认丝滑，是因为它给【文件夹图标本体】(SBFolderIconImageView /
// SBIconImageCrossfadeView / 60x60 毛玻璃)也套了圆角，动画从桌面图标放大到背景
// 全程都是圆的。3.1 为了修"缺角"把这些一起排除 → 图标变方角 → 圆↔方跳变。
// 真相：缺角只由【装 9 宫格图标的容器 SBFloatyFolderScrollView】被裁引起。
// 所以本版精确排除该容器(及其子类)，其余文件夹视觉层(含图标本体)全部恢复圆角。
static BOOL dcIsFolderVisual(const char *cn, BOOL isRoot, CALayer *layer) {
    if (!cn) return (layer && layer.mask != nil) ? YES : NO;
    // 【缺角根治】装文件夹内 app 图标的容器/图标本体/文字：绝不能套圆角+mask。
    // 只排除这些；文件夹外框、图标本体背景、毛玻璃都要圆（3.0 丝滑的作用层）。
    if (strstr(cn, "SBFloatyFolderScrollView")) return NO;   // 9 宫格图标容器
    if (strstr(cn, "SBIconListView")) return NO;             // app 图标列表
    if (strstr(cn, "SBIconView")) return NO;                 // 单个 app 图标本体
    if (strstr(cn, "SBIconImageView")) return NO;            // app 图标图片
    if (strstr(cn, "SBFTouchPassThrough")) return NO;
    if (strstr(cn, "SBIconLegibilityLabel") || strstr(cn, "Legibility")) return NO;
    if (strstr(cn, "Label") || strstr(cn, "Text")) return NO;
    if (strstr(cn, "PageControl") || strstr(cn, "Badge")) return NO;
    if (strstr(cn, "GridWrapper")) return NO;
    // 4.0.0 缺角根治（DIAG-6 dump#3 铁证）：SBFolderIconImageView b=55x55
    // cr=28.6 masks=1 是【装 9 宫格预览的容器】，给它套 masksToBounds 会把
    // 右上角那枚预览图标裁掉 —— 用户说的"文件夹内图标从桌面看右上角有问题"。
    // SBIconImageCrossfadeView 同理是包着图标本体的容器，套 masks 会造成
    // 图标本体双重裁切。这两个容器层一律 NO（不裁内容）；
    // 它们的【背景毛玻璃 MTMaterialView】仍由下方白名单 + MTMaterialView 独立
    // hook 保持圆角，图标本体由 dcRoundAppIcon 单独套连续圆角 —— 该圆的圆、
    // 不该裁的不裁。
    if (strstr(cn, "SBFolderIconImageView")) return NO;      // 容器：勿裁 9 宫格预览
    if (strstr(cn, "SBIconImageCrossfadeView")) return NO;   // 容器：勿双重裁图标
    // 需要圆角的文件夹视觉层：只留真正的【背景层】，不含图标容器。
    if (strstr(cn, "SBFloatyFolderBackgroundClipView")) return YES;
    if (strstr(cn, "SBFolderBackgroundView")) return YES;
    if (strstr(cn, "SBFloatyFolderView")) return isRoot ? NO : YES;
    if (strstr(cn, "MTMaterialView")) return YES;
    if (strstr(cn, "Folder") || strstr(cn, "Background") ||
        strstr(cn, "Clip")) return YES;
    return (layer && layer.mask != nil) ? YES : NO;
}

// 2.7.0：遍历视图树，layer 圆角与 mask.path 一起改（动画中逐帧调用）
static void dcApplyCornerTree(UIView *root) {
    if (!dcEnabled || root == nil || ![root isKindOfClass:[UIView class]]) return;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        NSInteger budget = 160;
        while (queue.count && budget-- > 0) {
            UIView *v = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            CALayer *layer = v.layer;
            const char *cn = object_getClassName(v);
            if (dcIsFolderVisual(cn, (v == root), layer)) {
                dcRoundOneLayer(layer, v.bounds);
            }
            // 4.7.3【DIAG-17 关键补链】crossfade 每次把 contents 换回系统方图后，
            // 原有的 dcApplyCornerTree 只写 layer 圆角、不重写 contents → 图标仍是方图。
            // 这里对所有 SBIconImageView 补一次显示层烘焙写回；dcBakeContentsLayer 内部
            // 有真幂等(半径未变且 contents 仍是我们写的图则零开销跳过)，不耗电、不卡顿。
            if (cn && strstr(cn, "SBIconImageView")) {
                dcBakeContentsLayer(v);
            }
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// ====================================================================
// 【3.1.0 根因修复 —— 真机 DIAG 日志实证】
// 日志视图树证明：文件夹背景的毛玻璃 MTMaterialView 自带 cr=38 圆角，
// 但被外层 SBFloatyFolderBackgroundClipView（masks=1, cr=0.0 方角）裁成方形。
// 而 dcApplyCornerTree 第一行有 `if (!dcEnabled || !dcCornerOn) return;` 子开关 gate，
// 一旦 CornerEnabled 运行时读到 NO，整棵树的圆角全部不写 → 原样方形。
// 修复：给这个"方形元凶"单独加一条直销圆角的钩子：
//   ① 只认总开关 dcEnabled（不再被 CornerEnabled 子开关 gate 挡住）；
//   ② 每次 layout/setBounds/setCornerRadius 都写一个保底连续圆角；
//   ③ 同步处理它的 mask（有 mask 时同样改圆角路径），避免 mask 覆盖 layer 圆角。
// 与 2.7.0 的遍历逻辑并存，双保险；不改图标大小、不动任何手势、零外部依赖。
// ====================================================================
static BOOL dcHitClipCornerLogged = NO;
static void dcForceClipCorner(UIView *v) {
    if (!dcEnabled || v == nil || ![v isKindOfClass:[UIView class]]) return;
    @try {
        // 3.1.0：只给真正的背景层套圆角。动画回调曾把 root（SBFloatyFolderView
        // 375x812）传进来，给全屏容器设 masksToBounds 有裁内容风险 —— 挡掉。
        const char *cn = object_getClassName(v) ?: "";
        BOOL isBg = strstr(cn, "SBFloatyFolderBackgroundClipView") ||
                    strstr(cn, "SBFolderBackgroundView") ||
                    strstr(cn, "MTMaterialView");
        if (!isBg) return;
        CALayer *layer = v.layer;
        CGRect b = v.bounds;
        CGFloat side = MIN(b.size.width, b.size.height);
        if (side <= 0) return;
        // 4.0.0：这个函数只接背景层（调用前 isBg 已过滤），撤掉 3.1 的 side<150
        // 门槛；圆角一律走分级 dcFolderRadius。3.3 的无动画压制也一并撤掉
        // （animKeys=0 证明无系统动画，setDisableActions 反压缩放动画）。
        CGFloat rad = dcFolderRadius(b);
        if (rad < 8) rad = 8;                 // 最小可见圆角，杜绝 cr=0
        if ([layer respondsToSelector:@selector(setCornerCurve:)])
            layer.cornerCurve = kCACornerCurveContinuous;
        layer.masksToBounds = YES;
        layer.cornerRadius = rad;
        CALayer *m = layer.mask;
        if (m && [m isKindOfClass:[CAShapeLayer class]]) {
            CAShapeLayer *sl = (CAShapeLayer *)m;
            CGRect mb = m.bounds;
            if (mb.size.width > 0 && mb.size.height > 0) {
                CGFloat mrad = MIN(rad, MIN(mb.size.width, mb.size.height) / 2.0);
                if (mrad < 1) mrad = 1;
                sl.path = [UIBezierPath bezierPathWithRoundedRect:
                           CGRectMake(0, 0, mb.size.width, mb.size.height)
                                                cornerRadius:mrad].CGPath;
            }
        }
        if (!dcHitClipCornerLogged) {
            dcHitClipCornerLogged = YES;
            // 4.0.0 诊断：rad 会随 corner/scale 滑块变化；pres 报告 presentation
            // 圆角（正常动画中应≈rad，静态时 -1 表示无 presentation layer）。
            CGFloat presCR = layer.presentationLayer ? layer.presentationLayer.cornerRadius : -1;
            char msg[240];
            snprintf(msg, sizeof(msg), "DIAG HIT 4.7.5 force clip corner rad=%.1f side=%.0f enabled=%d corner=%.1f scale=%.2f sizeOn=%d pres=%.1f",
                     rad, side, dcEnabled ? 1 : 0, dcCorner, dcScale, dcSizeOn ? 1 : 0, presCR);
            dcDiagLog(msg);
        }
    } @catch (NSException *e) {}
}

// 3.1.0 诊断：专门报告真正画文件夹背景的 MTMaterialView 圆角是否写入成功。
// 一次性 + 记录最后一次值，避免刷屏。判读：cr>0 且 masks=1 → 毛玻璃已变圆。
static BOOL dcMaterialLogged = NO;
static void dcDiagReportMaterial(UIView *root) {
    if (dcMaterialLogged || root == nil) return;
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
        int budget = 120;
        while (queue.count && budget-- > 0) {
            UIView *v = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "?";
            if (strstr(cn, "Material")) {
                char msg[220];
                snprintf(msg, sizeof(msg),
                         "DIAG 4.7.5 MATERIAL cr=%.1f masks=%d bounds=%.0fx%.0f enabled=%d corner=%.1f",
                         v.layer.cornerRadius, v.layer.masksToBounds,
                         v.bounds.size.width, v.bounds.size.height,
                         dcEnabled ? 1 : 0, dcCorner);
                dcDiagLog(msg);
                dcMaterialLogged = YES;
                return;
            }
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// 动画期间记录活跃视图：缩放动画的主体是桌面文件夹图标 + 展开后的浮动文件夹
static __weak UIView *dcActiveFolderView = nil;
static __weak UIView *dcActiveFolderIcon = nil;
static BOOL dcAnimLogged = NO;

// 3.1.0 每个 hook 命中标记（一次即可，回答"到底有没有被调用"）
static BOOL dcHit_floaty_init = NO, dcHit_floaty_layout = NO, dcHit_floaty_bounds = NO;
static BOOL dcHit_icon_crossfade = NO, dcHit_icon_prepare = NO, dcHit_icon_layout = NO;
static BOOL dcHit_crossfade_updatemask = NO, dcHit_crossfade_prepgeom = NO, dcHit_crossfade_layout = NO;
static BOOL dcHit_zoom_anim = NO;
#define DCDIAG_HIT(flag, name) do { if (!(flag)) { (flag) = YES; dcDiagLog("DIAG HIT " name); } } while (0)

%hook SBFloatyFolderView
- (id)initWithConfiguration:(id)configuration {
    id inst = %orig;
    if (inst) {
        if (dcFolderViews) [dcFolderViews addObject:inst];
        dcActiveFolderView = (UIView *)inst;
        DCDIAG_HIT(dcHit_floaty_init, "SBFloatyFolderView initWithConfiguration:");
    }
    return inst;
}
- (double)cornerRadius {
    double orig = %orig;
    if (!dcEnabled || ![(id)self respondsToSelector:@selector(bounds)]) return orig;
    double rad = dcFolderRadius([(id)self bounds]);
    return rad > 0 ? rad : orig;
}
- (void)setCornerRadius:(double)radius { %orig; dcApplyCornerTree((UIView *)self); }
- (void)layoutSubviews {
    %orig;
    DCDIAG_HIT(dcHit_floaty_layout, "SBFloatyFolderView layoutSubviews");
    dcApplyCornerTree((UIView *)self);
    dcDiagDumpTree((UIView *)self, "floaty-layout");
}
// 开合动画中 frame/bounds 每帧变化：逐帧重算，圆角连续跟随
- (void)setBounds:(CGRect)bounds {
    %orig;
    DCDIAG_HIT(dcHit_floaty_bounds, "SBFloatyFolderView setBounds:");
    dcApplyCornerTree((UIView *)self);
}
- (void)setFrame:(CGRect)frame { %orig; dcApplyCornerTree((UIView *)self); }
%end

// 开合动画逐帧跟随圆角
%hook SBFolderIconImageView
// 【4.7.3】渲染层 info 入口：文件夹图标本体的圆角同样由系统按 info.ccr 决定
- (SBIconImageInfo)iconImageInfo {
    SBIconImageInfo info = %orig;
    return dcInfoWithCorner((UIView *)self, info);
}
- (void)setFloatyFolderCrossfadeFraction:(double)fraction {
    %orig;
    DCDIAG_HIT(dcHit_icon_crossfade, "SBFolderIconImageView setFloatyFolderCrossfadeFraction:");
    if (!dcEnabled) return;
    dcActiveFolderIcon = (UIView *)self;
    if (!dcAnimLogged) { dcAnimLogged = YES; dcLog("DesktopCustom 4.7.5 folder animation round active"); }
    UIView *bg = [(id)self respondsToSelector:@selector(backgroundView)] ? [(id)self backgroundView] : nil;
    if (bg) { dcForceClipCorner(bg); dcApplyCornerTree(bg); }
    dcApplyCornerTree((UIView *)self);
    // 3.1.0：动画期间对活跃浮动文件夹遍历【整棵子树】，才能覆盖到真正画背景的毛玻璃
    UIView *fv = dcActiveFolderView;
    if (fv) { dcForceClipCorner(fv); dcApplyCornerTree(fv); dcDiagReportMaterial(fv); }
    dcDiagDumpTree((UIView *)self, "icon-crossfade");
}
- (void)prepareToCrossfadeWithFloatyFolderView:(id)view allowFolderInteraction:(BOOL)allow {
    %orig;
    DCDIAG_HIT(dcHit_icon_prepare, "SBFolderIconImageView prepareToCrossfadeWithFloatyFolderView:");
    dcActiveFolderIcon = (UIView *)self;
    if (view) dcActiveFolderView = (UIView *)view;
    if (dcEnabled) dcApplyCornerTree((UIView *)view);
}
- (void)layoutSubviews {
    %orig;
    DCDIAG_HIT(dcHit_icon_layout, "SBFolderIconImageView layoutSubviews");
    dcApplyCornerTree((UIView *)self);
}
%end

%hook SBFloatyFolderBackgroundClipView
// 3.1.0：这是裁掉毛玻璃圆角的方形元凶，单独强制圆角（不受 CornerEnabled 子开关 gate 影响）
- (void)layoutSubviews {
    %orig;
    dcForceClipCorner((UIView *)self);
    dcApplyCornerTree((UIView *)self);
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    dcForceClipCorner((UIView *)self);
}
- (void)setCornerRadius:(double)radius {
    %orig;
    dcForceClipCorner((UIView *)self);
}
%end

// 3.1.0：真正画文件夹背景的毛玻璃。它自带 cr=38 但 masks=0（圆角被系统忽略→方形）。
// 独立 hook 保证每次布局/尺寸变化都把连续圆角写回去，动画中也不会被重置成方。
// 关键安全门：MTMaterialView 在通知/控制中心也用，必须确认祖先是文件夹才动手，绝不误伤别处。
static BOOL dcIsInsideFolder(UIView *v) {
    UIView *cur = v;
    int depth = 0;
    BOOL sawRealFolder = NO;
    @try {
        while (cur != nil && depth++ < 12) {
            const char *cn = object_getClassName(cur) ?: "";
            // 【4.0.0 动画根治】桌面文件夹图标本体（SBFolderIconImageView /
            // SBIconImageCrossfadeView）及其 60x60 毛玻璃【必须】算文件夹视觉层：
            // 3.0 正是给它们套圆角才让开合动画全程连续。3.1 把它们排除 → 图标
            // 变方角 → 圆↔方跳变。
            // 真正导致"缺角"的是装 9 宫格 app 图标的容器 SBFloatyFolderScrollView
            // 与 SBIconListView —— 只有遇到这两类才算"不该改"，立即返回 NO。
            if (strstr(cn, "SBFloatyFolderScrollView") ||
                strstr(cn, "SBIconListView") ||
                strstr(cn, "SBIconView")) return NO;
            // 文件夹背景 / 图标本体 / crossfade 都算文件夹视觉层
            if (strstr(cn, "SBFloatyFolderBackgroundClipView") ||
                strstr(cn, "SBFolderBackgroundView") ||
                strstr(cn, "SBFloatyFolderView") ||
                strstr(cn, "SBFolderIconImageView") ||
                strstr(cn, "SBIconImageCrossfadeView")) sawRealFolder = YES;
            cur = cur.superview;
        }
    } @catch (NSException *e) {}
    return sawRealFolder;
}

%hook MTMaterialView
- (void)layoutSubviews {
    %orig;
    if (!dcEnabled) return;
    UIView *me = (UIView *)self;
    if (!dcIsInsideFolder(me)) return;
    @try { dcRoundOneLayer(me.layer, me.bounds); } @catch (NSException *e) {}
}
- (void)setBounds:(CGRect)bounds {
    %orig;
    if (!dcEnabled) return;
    UIView *me = (UIView *)self;
    if (!dcIsInsideFolder(me)) return;
    @try { dcRoundOneLayer(me.layer, bounds); } @catch (NSException *e) {}
}
%end

%hook SBFolderIconBackgroundView
- (void)layoutSubviews { %orig; dcApplyCornerTree((UIView *)self); }
%end

%hook SBFolderIconView
- (void)layoutSubviews { %orig; dcApplyCornerTree((UIView *)self); }
%end

// ====================================================================
// 【2.7.0 真机 hook 点】视频实证：开合动画中背景是方形，回桌面割裂。
// 反汇编真机 SnowBoard（已验证文件夹圆角动画）确认两条关键路径：
//   SBIconImageCrossfadeView : _updateCornerMask / prepareGeometry / updateCorners /
//                              setMaskedCorners: / prepareToCrossfadeImageWithView:...
//   SBFolderIconZoomAnimator : _performAnimationToFraction:...  ← 缩放动画真正逐帧路径
// 2.6.0 漏掉后者，且只设 layer.cornerRadius 不改 mask.path（系统用 mask 画方形遮罩）。
// 2.7.0 全部补齐：逐帧 + layer 与 mask 双改，按当前 bounds 实时算 continuous 圆角。
// ====================================================================
static BOOL dcCrossfadeLogged = NO;

%hook SBIconImageCrossfadeView
- (void)_updateCornerMask {
    %orig;
    DCDIAG_HIT(dcHit_crossfade_updatemask, "SBIconImageCrossfadeView _updateCornerMask");
    if (!dcEnabled) return;
    if (!dcCrossfadeLogged) { dcCrossfadeLogged = YES; dcLog("DesktopCustom 4.7.5 crossfade corner hook active"); }
    dcApplyCornerTree((UIView *)self);
    // 4.7.5 关键补链：dcApplyCornerTree 的白名单明确排除 App 图标路径
    // （SBIconView / SBIconImageView / SBIconImageCrossfadeView 全 NO），
    // 而系统正是在这里按【原生 ccr】重写 App 图标裁切容器的圆角 ——
    // 我们在 setImage:/layout 写进去的值每次都被抹掉，图标因此永远不跟随滑块。
    // 这里在 %orig 之后把我们的目标圆角再写回去，系统算它的、我们写我们的。
    dcReassertCrossfadeClip((UIView *)self);
}
- (void)prepareGeometry {
    %orig;
    DCDIAG_HIT(dcHit_crossfade_prepgeom, "SBIconImageCrossfadeView prepareGeometry");
    if (!dcEnabled) return;
    dcApplyCornerTree((UIView *)self);
    dcReassertCrossfadeClip((UIView *)self);
    dcDiagDumpTree((UIView *)self, "crossfade-geom");
}
- (void)updateCorners {
    %orig;
    if (!dcEnabled) return;
    dcApplyCornerTree((UIView *)self);
    dcReassertCrossfadeClip((UIView *)self);
}
- (void)setMaskedCorners:(NSUInteger)corners {
    %orig;
    if (!dcEnabled) return;
    dcApplyCornerTree((UIView *)self);
    dcReassertCrossfadeClip((UIView *)self);
}
// 原生为 crossfade 准备的视图：orig 之后立刻给它套圆角，避免第一帧就是方形
- (void)prepareToCrossfadeImageWithView:(id)view crossfadeType:(NSInteger)type maskCorners:(BOOL)maskCorners trueCrossfade:(BOOL)trueCrossfade anchorPoint:(CGPoint)anchorPoint {
    %orig;
    if (!dcEnabled) return;
    if ([view isKindOfClass:[UIView class]]) dcApplyCornerTree((UIView *)view);
}
- (void)layoutSubviews {
    %orig;
    DCDIAG_HIT(dcHit_crossfade_layout, "SBIconImageCrossfadeView layoutSubviews");
    if (!dcEnabled) return;
    dcApplyCornerTree((UIView *)self);
    dcReassertCrossfadeClip((UIView *)self);
    dcDiagDumpTree((UIView *)self, "crossfade-layout");
}
%end

// 4.0.0 中间帧诊断：节流打印 clip 层在动画过程中的实时短边 / 目标半径 /
// model 圆角 / presentation 圆角。判读：side 从 60→288 时 rad 应连续爬升
// （不再在 150 处从 13 跳到 37.7），且 modelCR≈rad。
static int dcZoomFrameTick = 0;
static void dcDiagZoomFrame(UIView *fv, double fraction) {
    if (!fv) return;
    if ((dcZoomFrameTick++ % 4) != 0) return;   // 每 4 帧打一次，避免刷屏
    @try {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:fv];
        int budget = 80;
        while (queue.count && budget-- > 0) {
            UIView *v = [queue objectAtIndex:0];
            [queue removeObjectAtIndex:0];
            if (![v isKindOfClass:[UIView class]]) continue;
            const char *cn = object_getClassName(v) ?: "";
            if (strstr(cn, "SBFloatyFolderBackgroundClipView")) {
                CALayer *layer = v.layer;
                CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
                CGFloat target = dcFolderRadius(v.bounds);
                CGFloat modelCR = layer.cornerRadius;
                CGFloat presCR = layer.presentationLayer ? layer.presentationLayer.cornerRadius : -1;
                char msg[240];
                snprintf(msg, sizeof(msg), "DIAG ZOOM mid frac=%.2f side=%.0f target=%.1f modelCR=%.1f presCR=%.1f",
                         fraction, side, target, modelCR, presCR);
                dcDiagLog(msg);
                return;
            }
            for (UIView *s in [v subviews]) {
                if ([s isKindOfClass:[UIView class]]) [queue addObject:s];
            }
        }
    } @catch (NSException *e) {}
}

// 缩放动画逐帧核心：folder 从图标放大到全屏 / 从全屏收回图标都走这里
%hook SBFolderIconZoomAnimator
- (void)_performAnimationToFraction:(double)fraction withCentralAnimationSettings:(id)settings delay:(double)delay alreadyAnimating:(BOOL)alreadyAnimating sharedCompletion:(id)completion {
    // 4.7.3：每帧刷新时间戳（不论 fraction），dcBakeContentsLayer 见 0.25s 内有帧
    // 就跳过位图写回 → 消除九宫格收缩；动画一停时间戳自然过期、自动恢复写回。
    // 不再用布尔标志，根治 4.7.0 动画被中断时标志卡死导致滑块不跟随的回归。
    dcLastZoomFrameTime = dcNowSec();
    %orig;
    DCDIAG_HIT(dcHit_zoom_anim, "SBFolderIconZoomAnimator _performAnimationToFraction:");
    if (!dcEnabled) return;
    if (!dcCrossfadeLogged) { dcCrossfadeLogged = YES; dcLog("DesktopCustom 4.7.5 zoom animator round active"); }
    UIView *fv = dcActiveFolderView;
    UIView *fi = dcActiveFolderIcon;
    if (fv) { dcForceClipCorner(fv); dcApplyCornerTree(fv); dcDiagReportMaterial(fv); }
    if (fi) dcApplyCornerTree(fi);
    dcDiagZoomFrame(fv, fraction);
    static BOOL dcZoomFrameLogged = NO;
    if (!dcZoomFrameLogged) {
        dcZoomFrameLogged = YES;
        dcDiagLog("DIAG ZOOM anim frame hit 4.7.5 zoom-debounce-ts");
    }
}
%end

// 4.3.0：文件夹九宫格预览重建链路（按 SnowBoardBase 反汇编实证的刷新流程还原）。
// 九宫格预览不是一组独立小视图，而是 SBFolderIconImageCache 里的【合成位图】：
//   SBFolderIcon.iconImageWithInfo: → 从缓存/新合成一张 45x45 预览图（SBFolderIcon 模型
//   被 dcModelNoRounding 跳过，所以这张合成图不能再整体裁圆）。
// 因此九宫格小图标变圆的唯一途径是：在小图标位图生成时烘焙圆角（iconImageWithInfo: /
// generateIconImage* 已被 hook），然后【把 SBFolderIconImageCache 换成新实例】逼迫
// SpringBoard 用新烘焙的小图标重新合成预览图。SnowBoard 的
// +[SnowBoardSBIconManager refreshAllHomescreenIconsClearingCaches:] 正是这么做的：
//   ① [rootFolderController iconModel] reloadIcons
//   ② 在 _rootFolderController 上新建并 setFolderIconImageCache:
//      (优先 initWithListLayout:[oldCache listLayout]，否则 alloc/init)
//   ③ 遍历展示中的图标视图：icon purgeCachedImages → view clearCachedImages /
//      reloadIconImage / updateImageAnimated:NO
//   ④ enumerateDisplayedIconViewsUsingBlock: 再刷一遍，0.25s 后补刷一次
// （4.3.0 之前误以为 SpringBoard 的 SBIconController 自己有
//   refreshAllHomescreenIconsClearingCaches: —— 它其实是 SnowBoard 自己的方法，调用无效果。）
static BOOL dcFolderRefreshLogged = NO;

static void dcRefreshIconViewNow(id iconView) {
    if (!iconView) return;
    @try {
        SEL selIcon = @selector(icon);
        id icon = [iconView respondsToSelector:selIcon] ? ((id (*)(id, SEL))objc_msgSend)(iconView, selIcon) : nil;
        if (icon && [icon respondsToSelector:@selector(purgeCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(icon, @selector(purgeCachedImages));
        if ([iconView respondsToSelector:@selector(clearIconImageInfo)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(clearIconImageInfo));
        if ([iconView respondsToSelector:@selector(clearCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(clearCachedImages));
        if ([iconView respondsToSelector:@selector(_clearCachedImages)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(_clearCachedImages));
        if ([iconView respondsToSelector:@selector(reloadIconImage)])
            ((void (*)(id, SEL))objc_msgSend)(iconView, @selector(reloadIconImage));
        if ([iconView respondsToSelector:@selector(updateImageAnimated:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(iconView, @selector(updateImageAnimated:), NO);
        if ([iconView respondsToSelector:@selector(iconBackgroundView)]) {
            id bg = ((id (*)(id, SEL))objc_msgSend)(iconView, @selector(iconBackgroundView));
            if (bg && [bg respondsToSelector:@selector(updateCorners)])
                ((void (*)(id, SEL))objc_msgSend)(bg, @selector(updateCorners));
        }
        // 4.7.3：滑块变化经 refresh 链路时，直接给原生裁切容器设圆角（实时跟随）
        if ([iconView isKindOfClass:[UIView class]])
            dcRoundIconClipContainer((UIView *)iconView);
    } @catch (NSException *e) {}
}

static void dcRefreshFolderPreviews(void) {
    @try {
        Class icCls = objc_getClass("SBIconController");
        if (!icCls || ![icCls respondsToSelector:@selector(sharedInstance)]) return;
        id ctrl = ((id (*)(id, SEL))objc_msgSend)((id)icCls, @selector(sharedInstance));
        if (!ctrl) return;
        SEL selRoot = NSSelectorFromString(@"_rootFolderController");
        id rootFC = [ctrl respondsToSelector:selRoot] ? ((id (*)(id, SEL))objc_msgSend)(ctrl, selRoot) : nil;
        if (!rootFC) return;

        // ① reload icon model（SnowBoard clearingCaches=YES 路径同款）
        BOOL modelReloaded = NO;
        SEL selIconModel = @selector(iconModel);
        id model = [rootFC respondsToSelector:selIconModel]
                   ? ((id (*)(id, SEL))objc_msgSend)(rootFC, selIconModel) : nil;
        if (model && [model respondsToSelector:@selector(reloadIcons)]) {
            ((void (*)(id, SEL))objc_msgSend)(model, @selector(reloadIcons));
            modelReloaded = YES;
        }

        // ② 换掉 SBFolderIconImageCache：缓存里的旧合成预览图作废 → 强制重合成
        Class ficCls = objc_getClass("SBFolderIconImageCache");
        BOOL cacheReset = NO;
        SEL selGet = NSSelectorFromString(@"folderIconImageCache");
        SEL selSet = NSSelectorFromString(@"setFolderIconImageCache:");
        if (ficCls && [rootFC respondsToSelector:selGet] && [rootFC respondsToSelector:selSet]) {
            id oldCache = ((id (*)(id, SEL))objc_msgSend)(rootFC, selGet);
            SEL selInitLayout = NSSelectorFromString(@"initWithListLayout:");
            SEL selListLayout = NSSelectorFromString(@"listLayout");
            id newCache = nil;
            if ([ficCls instancesRespondToSelector:selInitLayout] && oldCache &&
                [oldCache respondsToSelector:selListLayout]) {
                id layout = ((id (*)(id, SEL))objc_msgSend)(oldCache, selListLayout);
                if (layout) {
                    id alloced = ((id (*)(id, SEL))objc_msgSend)((id)ficCls, @selector(alloc));
                    newCache = ((id (*)(id, SEL, id))objc_msgSend)(alloced, selInitLayout, layout);
                }
            }
            if (!newCache) {
                id alloced = ((id (*)(id, SEL))objc_msgSend)((id)ficCls, @selector(alloc));
                newCache = ((id (*)(id, SEL))objc_msgSend)(alloced, @selector(init));
            }
            if (newCache) {
                ((void (*)(id, SEL, id))objc_msgSend)(rootFC, selSet, newCache);
                cacheReset = YES;
            }
        }

        // ③ 重建后逐个刷新已登记的图标视图 / 文件夹图标视图（桌面、文件夹内、Dock）
        if (dcImageViews) {
            for (id iv in [dcImageViews allObjects]) dcRefreshIconViewNow(iv);
        }
        if (dcFolderViews) {
            for (id fv in [dcFolderViews allObjects]) {
                dcRefreshIconViewNow(fv);
                @try { if ([fv respondsToSelector:@selector(setNeedsLayout)]) [fv setNeedsLayout]; }
                @catch (NSException *e) {}
            }
        }

        // ④ enumerateDisplayedIconViewsUsingBlock: 全量刷一遍当前展示中的图标视图
        SEL selEnum = NSSelectorFromString(@"enumerateDisplayedIconViewsUsingBlock:");
        if ([rootFC respondsToSelector:selEnum]) {
            void (^blk)(id) = ^(id iconView) { dcRefreshIconViewNow(iconView); };
            ((void (*)(id, SEL, id))objc_msgSend)(rootFC, selEnum, blk);
            // SnowBoard 在 enumerate 之后还会 dispatch_after 再刷一次，兜住异步重合成
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    if ([rootFC respondsToSelector:selEnum]) {
                        void (^blk2)(id) = ^(id iconView) { dcRefreshIconViewNow(iconView); };
                        ((void (*)(id, SEL, id))objc_msgSend)(rootFC, selEnum, blk2);
                    }
                } @catch (NSException *e) {}
            });
        }

        if (!dcFolderRefreshLogged) {
            dcFolderRefreshLogged = YES;
            char buf[220];
            snprintf(buf, sizeof(buf), "DIAG 4.7.5 folder preview cache reset=%d modelReload=%d",
                     cacheReset ? 1 : 0, modelReloaded ? 1 : 0);
            dcDiagLog(buf);
        }
    } @catch (NSException *e) {}
}

// ---- 设置变更后：安全刷新 ----
static void dcRefreshIcons(void) {
    @autoreleasepool {
        dcPurgeCaches();
        dcApplyHomeIcons();
        dcRefreshFolderPreviews();
        if (dcFolderViews) {
            for (id fv in dcFolderViews) {
                @try {
                    dcApplyCornerTree((UIView *)fv);
                    if ([fv respondsToSelector:@selector(setNeedsLayout)]) [fv setNeedsLayout];
                } @catch (NSException *e) {}
            }
        }
        dcLog("DesktopCustom 4.7.5 refresh applied");
        // 【4.7.3】等系统布局完再采样真实状态（必要时补写一次裁切容器圆角）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcSampleIconState(); });
    }
}

// 【黑屏修复 2.6.0】等 SpringBoard 完全启动后再注册 root config 并刷新。
// 用 dispatch_once 保证通知与延迟兜底只执行一次；回调里才首次触碰私有单例。
static void dcOnSpringBoardReady(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @autoreleasepool {
            dcRootConfigFromProvider();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ dcRefreshIcons(); });
            dcLog("DesktopCustom 4.7.5 springboard ready (deferred, no ctor private access)");
            // 3.1.0 诊断：运行时探针（纯读取），报告类/方法存在性
            dcDiagLog("DIAG ===== DesktopCustom 4.7.5 DIAG build loaded =====");
            dcDiagProbeClasses();
            // 4.0.0：全类名扫描，抓真机 widget/badge/grid 的真实类名（诊断一次）
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ dcDiagScanAllClasses(); });
            // 【4.7.3】启动后采样一次真实生效状态（对照 DIAG STATE）
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ dcSampleIconState(); });
        }
    });
}

static void dcOnSettingsChanged(CFNotificationCenterRef center, void *observer,
                                CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    @autoreleasepool {
        dcReloadPrefs();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcRefreshIcons(); });
    }
}

// 4.0.0：对齐 SnowBoard —— 在 SpringBoard 启动完成时首帧前 apply，
// 不再等 3 秒兜底（那样图标会先按原生尺寸渲染，再突然跳变）。
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    dcOnSpringBoardReady();
}
%end

%ctor {
    @autoreleasepool {
        %init;
        // 4.0.0：图标位图生成 hook 只在 SBIcon 真的实现生成选择器时安装。
        // 纯类/方法存在性判断（objc_getClass + instancesRespondToSelector），不触碰任何单例，
        // ctor 内绝对安全。selector 不存在时该 hook 永不触发，零副作用。
        Class sbIconCls = objc_getClass("SBIcon");
        if (sbIconCls && [sbIconCls instancesRespondToSelector:NSSelectorFromString(@"generateIconImageWithInfo:")]) {
            %init(DCIconGenA);
            dcDiagLog("DIAG GEN A installed (generateIconImageWithInfo:)");
        }
        if (sbIconCls && [sbIconCls instancesRespondToSelector:NSSelectorFromString(@"iconImageWithInfo:")]) {
            %init(DCIconGenB);
            dcDiagLog("DIAG GEN B installed (iconImageWithInfo:)");
        }
        if (sbIconCls && [sbIconCls instancesRespondToSelector:NSSelectorFromString(@"generateIconImage:")]) {
            %init(DCIconGenC);
            dcDiagLog("DIAG GEN C installed (generateIconImage:)");
        }
        dcDiagLog("DIAG GEN groups evaluated (cache getter always covers corner)");
        // 4.0.0 诊断首行横幅：只要 dylib 被 dyld 加载，这行一定出现（在任何私有单例访问之前）
        dcDiagLog("DIAG ===== ctor reached, DesktopCustom 4.7.5 DIAG dylib LOADED into process =====");
        dcImageViews = [NSHashTable weakObjectsHashTable];
        dcFolderViews = [NSHashTable weakObjectsHashTable];
        dcPristineMap = [NSMapTable weakToStrongObjectsMapTable];  // 4.7.3 烘焙图→原始图
        dcBakedCGOriginMap = [NSMutableDictionary dictionary];     // 4.7.3 CGImage→原始图
        dcReloadPrefs();
        // 【黑屏修复】ctor 内绝不触碰 SBIconController 等私有单例（启动早期未就绪会崩）。
        // 主路径交给 SpringBoard applicationDidFinishLaunching:；这里只留 3 秒
        // dispatch_once 兜底（万一该钩子没触发，仍能在启动完成后应用一次）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ dcOnSpringBoardReady(); });
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            NULL,
            (CFNotificationCallback)dcOnSettingsChanged,
            (CFStringRef)DC_NOTIFY,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        dcLog("DesktopCustom 4.7.5 ctor (deferred root setup; no startup private access)");
    }
}
