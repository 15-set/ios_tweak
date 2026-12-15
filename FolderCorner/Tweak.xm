// FolderCorner —— 桌面文件夹图标背景圆弧度（独立于 SnowBoard，优先级更高）
//
// 设计要点（对齐用户五项自检铁律）：
//  1. 不黑屏：纯 Theos 源码编译、ldid 正确签名，不改任何现成二进制的机器码 /
//     chained fixups / PAC。只 hook Objective-C 方法（MSHookMessageEx），调用原实现。
//  2. 无 bug：全程 nil / 类存在 / respondsToSelector 保护；hook 点只选布局方法，
//     不碰 SnowBoard 已 hook 的 crossfade 动画方法，避免 hook 链冲突。
//  3. 不耗电：偏好实时读但只做轻量 CFPreferences 读取，无定时器、无轮询、无常驻线程。
//  4. 清缓存可用：偏好读取 = CFPreferencesCopyAppValue + 真实 plist 文件回退两条路。
//  5. 优先级高于 SnowBoard：在 layoutSubviews 的【原实现之后】再套圆角，并清掉
//     SnowBoard 可能加的 shape mask，因此本插件最后落笔、覆盖 SnowBoard。
//
// 偏好域：com.king.foldercorner
//   CornerRadius : double  默认 27（范围 0~60）
//   Enabled      : bool    默认 YES

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#import <sys/stat.h>
#import <unistd.h>

#define FC_DOMAIN   @"com.king.foldercorner"
#define FC_KEY_R    @"CornerRadius"
#define FC_KEY_EN   @"Enabled"
#define FC_DEF_R    27.0
#define FC_LOG      @"/var/mobile/Library/Logs/FolderCorner.log"

// ---------------------------------------------------------------- 日志（启动一次，无高频写）

static void FCLog(NSString *msg) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[NSFileManager defaultManager] createDirectoryAtPath:[FC_LOG stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [@"" writeToFile:FC_LOG atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:FC_LOG];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

// ---------------------------------------------------------------- 偏好读取（实时 + 文件回退）

static NSDictionary *FCPlistFallback(void) {
    // RootHide / rootless 的真实偏好落盘路径；两条都试，取先读到的。
    static NSArray *paths = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        paths = @[
            @"/var/mobile/Library/Preferences/com.king.foldercorner.plist",
            @"/var/jb/var/mobile/Library/Preferences/com.king.foldercorner.plist"
        ];
    });
    for (NSString *p in paths) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if ([d isKindOfClass:[NSDictionary class]]) return d;
    }
    return nil;
}

static BOOL FCEnabled(void) {
    CFBooleanRef b = (CFBooleanRef)CFPreferencesCopyAppValue((__bridge CFStringRef)FC_KEY_EN,
                                                             (__bridge CFStringRef)FC_DOMAIN);
    if (b && CFGetTypeID(b) == CFBooleanGetTypeID()) {
        BOOL v = CFBooleanGetValue(b);
        CFRelease(b);
        return v;
    }
    if (b) CFRelease(b);
    NSDictionary *d = FCPlistFallback();
    if (d && [d objectForKey:FC_KEY_EN]) return [[d objectForKey:FC_KEY_EN] boolValue];
    return YES; // 默认开启
}

static double FCRadius(void) {
    CFNumberRef n = (CFNumberRef)CFPreferencesCopyAppValue((__bridge CFStringRef)FC_KEY_R,
                                                            (__bridge CFStringRef)FC_DOMAIN);
    double v = FC_DEF_R;
    if (n && CFGetTypeID(n) == CFNumberGetTypeID()) {
        if (CFNumberGetValue(n, kCFNumberDoubleType, &v)) {
            CFRelease(n);
            if (v >= 0.0 && v <= 60.0) return v;
        } else {
            CFRelease(n);
        }
    } else if (n) {
        CFRelease(n);
    }
    NSDictionary *d = FCPlistFallback();
    if (d && [d objectForKey:FC_KEY_R]) {
        double fv = [[d objectForKey:FC_KEY_R] doubleValue];
        if (fv >= 0.0 && fv <= 60.0) return fv;
    }
    return FC_DEF_R;
}

// ---------------------------------------------------------------- 圆角应用（覆盖 SnowBoard）

static void FCApplyCornerToLayer(CALayer *layer, double radius) {
    if (![layer isKindOfClass:[CALayer class]]) return;
    // 清掉 SnowBoard 可能加的 shape mask —— 这是"优先级高于 SnowBoard"的关键：
    // 先把别人的圆角遮罩摘掉，再用本插件的值落笔。
    if (layer.mask) layer.mask = nil;
    layer.masksToBounds = YES;
    layer.cornerRadius = (CGFloat)radius;
    if (@available(iOS 13.0, *)) {
        layer.cornerCurve = kCACornerCurveContinuous; // 系统连续圆角，和图标弧度观感一致
    }
}

static void FCApplyCornerToView(UIView *view) {
    if (![view isKindOfClass:[UIView class]]) return;
    if (!FCEnabled()) return;
    double r = FCRadius();
    FCApplyCornerToLayer(view.layer, r);

    // SnowBoard 在 SBFloatyFolderBackgroundClipView 上挂了关联 layer：
    // sb_folderBackgroundLayer / sparkFolderBackgroundLayer。用同名 selector 作为 key
    // 尝试取到并一并覆盖；取不到也不影响主 layer（全部 nil 保护）。
    SEL keys[] = {
        sel_registerName("sb_folderBackgroundLayer"),
        sel_registerName("sparkFolderBackgroundLayer")
    };
    for (int i = 0; i < 2; i++) {
        id obj = objc_getAssociatedObject(view, keys[i]);
        if ([obj isKindOfClass:[CALayer class]]) {
            FCApplyCornerToLayer((CALayer *)obj, r);
        }
    }
}

// ---------------------------------------------------------------- hook（原实现之后落笔）

static void (*orig_FolderIconBG_layout)(id, SEL);
static void hook_FolderIconBG_layout(id self, SEL _cmd) {
    if (orig_FolderIconBG_layout) orig_FolderIconBG_layout(self, _cmd);
    FCApplyCornerToView((UIView *)self);
}

static void (*orig_FloatyClip_layout)(id, SEL);
static void hook_FloatyClip_layout(id self, SEL _cmd) {
    if (orig_FloatyClip_layout) orig_FloatyClip_layout(self, _cmd);
    FCApplyCornerToView((UIView *)self);
}

static void (*orig_FolderIconView_layout)(id, SEL);
static void hook_FolderIconView_layout(id self, SEL _cmd) {
    if (orig_FolderIconView_layout) orig_FolderIconView_layout(self, _cmd);
    FCApplyCornerToView((UIView *)self);
}

%ctor {
    @autoreleasepool {
        // 同步偏好，确保跨进程写入可见
        CFPreferencesAppSynchronize((__bridge CFStringRef)FC_DOMAIN);
        double r = FCRadius();
        FCLog([NSString stringWithFormat:@"FolderCorner BUILD v1 - domain=%@ radius=%.1f enabled=%@",
               FC_DOMAIN, r, FCEnabled() ? @"YES" : @"NO"]);

        // 逐个类动态 hook：类不存在 / 方法不存在 -> 跳过，绝不崩溃
        Class c;
        c = objc_getClass("SBFolderIconBackgroundView");
        if (c && class_getInstanceMethod(c, @selector(layoutSubviews))) {
            MSHookMessageEx(c, @selector(layoutSubviews), (IMP)hook_FolderIconBG_layout,
                            (IMP *)&orig_FolderIconBG_layout);
            FCLog(@"hook SBFolderIconBackgroundView/layoutSubviews OK");
        }
        c = objc_getClass("SBFloatyFolderBackgroundClipView");
        if (c && class_getInstanceMethod(c, @selector(layoutSubviews))) {
            MSHookMessageEx(c, @selector(layoutSubviews), (IMP)hook_FloatyClip_layout,
                            (IMP *)&orig_FloatyClip_layout);
            FCLog(@"hook SBFloatyFolderBackgroundClipView/layoutSubviews OK");
        }
        c = objc_getClass("SBFolderIconView");
        if (c && class_getInstanceMethod(c, @selector(layoutSubviews))) {
            MSHookMessageEx(c, @selector(layoutSubviews), (IMP)hook_FolderIconView_layout,
                            (IMP *)&orig_FolderIconView_layout);
            FCLog(@"hook SBFolderIconView/layoutSubviews OK");
        }
    }
}
