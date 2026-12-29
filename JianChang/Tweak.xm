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
static NSString *const kJCPathLink = @"/var/jb/Library/Preferences/com.local.jianchang.plist";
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
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kJCPathLink];
        value = dict[key];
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

// 生命周期代码保留为待后续确认扩展 Bundle ID 后启用的模板；当前仅 SpringBoard 注入，
// 因此这里不生成 Logos hooks，也不会改动任何键盘扩展进程。
// 已有设备对照：旧 KeyboardPrewarm 在 respring 后仍未消除微信输入法首次卡顿；本插件不把预热当作已验证修复。
static void JCKeyboardLifecyclePending(void) {
    if (!JCEnabled() || !JCLogEnabled()) return;
    NSLog(@"[JianChang] keyboard lifecycle logging pending confirmed extension bundle ID");
}

%ctor {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (![bundleID isEqualToString:@"com.apple.SpringBoard"]) return;
    if (!JCEnabled()) return;
    %init(JCPrimary);
}
