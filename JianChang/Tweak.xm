#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreFoundation/CFPreferences.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// SpringBoard 无公开头文件，前置声明避免 "use of undeclared identifier"
@interface SpringBoard : NSObject
- (void)applicationDidFinishLaunching:(id)application;
@end

static NSString *const kJCDomain  = @"com.local.jianchang";
// RootHide 兼容软链 + 设备真实隐根路径（绝不拼接软链下的 var/mobile 路径）
static NSString *const kJCPathLink = @"/var/jb/Library/Preferences/com.local.jianchang.plist";
static NSString *const kJCPathReal = @"/var/containers/Bundle/Application/.jbroot-68F6BD9E326342AE/Library/Preferences/com.local.jianchang.plist";
static const NSTimeInterval kJCIdleDelay = 15.0;

static char kJCLoadTimeKey;
static char kJCAppearTimeKey;
static char kJCLayoutStateKey;

// 偏好真相源：cfprefsd 域优先；清缓存/沙盒读不到时回退真实 plist 文件
static id JCPrefValue(NSString *key, id fallback) {
    CFStringRef domain = (__bridge CFStringRef)kJCDomain;
    CFStringRef cfKey  = (__bridge CFStringRef)key;
    id value = nil;
    if (CFPreferencesAppSynchronize(domain)) {
        value = CFBridgingRelease(CFPreferencesCopyAppValue(cfKey, domain));
    }
    if (value == nil) {
        NSArray<NSString *> *paths = @[kJCPathLink, kJCPathReal];
        for (NSString *path in paths) {
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
            value = dict[key];
            if (value != nil) break;
        }
    }
    return value ?: fallback;
}

static BOOL JCBool(NSString *key, BOOL defaultValue) {
    id value = JCPrefValue(key, nil);
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) return [value boolValue];
    return defaultValue;
}

static BOOL JCEnabled(void)     { return JCBool(@"JCEnabled", YES); }
static BOOL JCIdleArm(void)     { return JCBool(@"JCIdleArm", YES); }
static BOOL JCMergeLayout(void) { return JCBool(@"JCMergeLayout", NO); }
static BOOL JCLogEnabled(void)  { return JCBool(@"JCLog", NO); }

static void JCLogLine(NSString *fmt, ...) {
    if (!JCLogEnabled()) return;
    va_list args;
    va_start(args, fmt);
    NSString *text = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[JianChang] %@", text);
}

%group JCPrimary
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!JCEnabled() || !JCIdleArm()) return;
        // 仅安排一次 15 秒后的轻量状态记录：不拉起键盘、不建常驻 timer、不做保活
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kJCIdleDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!JCEnabled() || !JCIdleArm()) return;
            UIApplicationState state = [UIApplication sharedApplication].applicationState;
            BOOL vcLoaded = (objc_getClass("UIInputViewController") != NULL);
            NSLog(@"[JianChang] idle-ready state=%ld inputVCClassLoaded=%d",
                  (long)state, vcLoaded);
            JCLogLine(@"idle-ready after %.0fs state=%ld merge=%d",
                      kJCIdleDelay, (long)state, JCMergeLayout());
        });
    });
}
%end
%end

// 键盘生命周期代码保留：独立分组，仅在非 SpringBoard 进程才 %init。
// 当前 filter 只注入 SpringBoard，本节在真机上完全不注册 swizzle。
// 等确认具体第三方键盘扩展 Bundle ID 后，单独建过滤 plist 再启用，禁止编造 Bundle ID。
%group JCKeyboardLifecycle
%hook UIInputViewController
- (void)viewDidLoad {
    BOOL log = JCEnabled() && JCLogEnabled();
    CFAbsoluteTime start = log ? CFAbsoluteTimeGetCurrent() : 0.0;
    %orig;
    if (log) {
        objc_setAssociatedObject(self, &kJCLoadTimeKey, @(start), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        JCLogLine(@"viewDidLoad %.2f ms", (CFAbsoluteTimeGetCurrent() - start) * 1000.0);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    BOOL log = JCEnabled() && JCLogEnabled();
    CFAbsoluteTime start = log ? CFAbsoluteTimeGetCurrent() : 0.0;
    %orig;
    if (log) {
        NSNumber *load = objc_getAssociatedObject(self, &kJCLoadTimeKey);
        double sinceLoad = load ? (start - load.doubleValue) * 1000.0 : -1.0;
        objc_setAssociatedObject(self, &kJCAppearTimeKey, @(start), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        JCLogLine(@"viewWillAppear %.2f ms (since viewDidLoad %.2f ms)",
                  (CFAbsoluteTimeGetCurrent() - start) * 1000.0, sinceLoad);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    BOOL log = JCEnabled() && JCLogEnabled();
    CFAbsoluteTime start = log ? CFAbsoluteTimeGetCurrent() : 0.0;
    %orig;
    if (log) {
        NSNumber *appear = objc_getAssociatedObject(self, &kJCAppearTimeKey);
        double sinceAppear = appear ? (start - appear.doubleValue) * 1000.0 : -1.0;
        JCLogLine(@"viewDidAppear %.2f ms (since viewWillAppear %.2f ms)",
                  (CFAbsoluteTimeGetCurrent() - start) * 1000.0, sinceAppear);
    }
}

// 合并重复布局（实验，默认关）：仅在极短时间内几何完全一致的冗余回调时最多跳过 2 次，
// 首次回调必执行 %orig；任何几何变化立即恢复 %orig，绝不改写 UIKit 布局参数。
- (void)viewDidLayoutSubviews {
    BOOL merge = JCEnabled() && JCMergeLayout();
    if (!merge) {
        %orig;
        return;
    }
    UIView *view = self.view;
    if (view == nil) {
        %orig;
        return;
    }
    NSString *boundsKey = NSStringFromCGRect(view.bounds);
    NSString *frameKey  = NSStringFromCGRect(view.frame);
    NSString *safeKey   = NSStringFromUIEdgeInsets(view.safeAreaInsets);
    NSInteger traitKey  = (NSInteger)self.traitCollection.hash;
    CFAbsoluteTime now  = CFAbsoluteTimeGetCurrent();

    NSDictionary *last = objc_getAssociatedObject(view, &kJCLayoutStateKey);
    BOOL sameGeom = NO;
    NSInteger skips = 0;
    BOOL duplicate = NO;
    if (last != nil) {
        sameGeom = [boundsKey isEqualToString:last[@"b"]] &&
                   [frameKey  isEqualToString:last[@"f"]] &&
                   [safeKey   isEqualToString:last[@"s"]] &&
                   (traitKey == [last[@"t"] integerValue]);
        skips = [last[@"k"] integerValue];
        if (sameGeom && (now - [last[@"ts"] doubleValue]) < 0.05 && skips < 2) {
            duplicate = YES;
        }
    }
    if (duplicate) {
        NSMutableDictionary *state = [last mutableCopy];
        state[@"k"]  = @(skips + 1);
        state[@"ts"] = @(now);
        objc_setAssociatedObject(view, &kJCLayoutStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        JCLogLine(@"merge: skip redundant layout #%ld", (long)(skips + 1));
        return;
    }
    %orig;
    objc_setAssociatedObject(view, &kJCLayoutStateKey,
        @{@"b": boundsKey, @"f": frameKey, @"s": safeKey,
          @"t": @(traitKey), @"ts": @(now), @"k": @(sameGeom ? skips + 1 : 0)},
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
%end
%end

%ctor {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if ([bundleID isEqualToString:@"com.apple.SpringBoard"]) {
        %init(JCPrimary);
    } else {
        %init(JCKeyboardLifecycle);
    }
}
