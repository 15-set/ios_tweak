#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <notify.h>
#import <string.h>

static NSString * const kAVDomain = @"com.15set.autovpncontrol";
static NSString * const kAVDefaultVPN = @"LightXtreme VPN";
static NSString * const kAVLogPath = @"/var/mobile/Library/Preferences/com.15set.autovpncontrol.log";
static id sConnection = nil;
static BOOL sBusy = NO;
static NSString *sLastForegroundBundle = nil;
static NSString *sLastScanSignature = nil;
static int sLockToken = 0;

static void AVLog(NSString *line) {
    NSString *text = [line stringByAppendingString:@"\n"];
    int fd = open(kAVLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { write(fd, text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]); close(fd); }
}

static id AVPref(NSString *key, id fallback) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVDomain);
    if (!value) return fallback;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result ?: fallback;
}

static BOOL AVEnabled(void) {
    return [AVPref(@"enabled", @NO) boolValue];
}

static NSString *AVSelectedVPN(void) {
    id value = AVPref(@"selectedVPN", kAVDefaultVPN);
    return [value isKindOfClass:[NSString class]] && [value length] ? value : kAVDefaultVPN;
}

static id AVSend(id receiver, NSString *selectorName);

static BOOL AVListContains(NSString *list, NSString *bundle) {
    if (!bundle.length) return NO;
    for (NSString *item in [list componentsSeparatedByString:@","]) {
        if ([[item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] isEqualToString:bundle]) return YES;
    }
    return NO;
}

static BOOL AVBoolSend(id receiver, NSString *selectorName) {
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (!receiver || ![receiver respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(receiver, sel);
}

static NSString *AVCurrentForegroundBundle(void) {
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    NSArray *apps = AVSend(controller, @"allApplications");
    NSMutableArray *observed = [NSMutableArray array];
    NSString *foreground = nil;
    NSUInteger appCount = [apps isKindOfClass:[NSArray class]] ? apps.count : 0;
    for (id app in apps) {
        NSString *bundle = AVSend(app, @"bundleIdentifier");
        if (![bundle isKindOfClass:[NSString class]] || !bundle.length) continue;
        id state = AVSend(app, @"processState");
        BOOL running = AVBoolSend(state, @"isRunning");
        BOOL isForeground = AVBoolSend(state, @"isForeground");
        if ([bundle isEqualToString:@"com.google.ios.youtube"] || isForeground) {
            [observed addObject:[NSString stringWithFormat:@"%@/%d/%d", bundle, running, isForeground]];
        }
        if (isForeground && !foreground) foreground = bundle;
    }
    NSString *signature = [NSString stringWithFormat:@"apps=%lu fg=%@ obs=%@", (unsigned long)appCount, foreground ?: @"(none)", [observed componentsJoinedByString:@","]];
    if (![signature isEqualToString:sLastScanSignature]) {
        sLastScanSignature = [signature copy];
        AVLog([NSString stringWithFormat:@"foreground-scan %@", signature]);
    }
    return foreground;
}

static id AVSend(id receiver, NSString *selectorName) {
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (!receiver || ![receiver respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(receiver, sel);
}

static void AVFinish(void) { sBusy = NO; }

static void AVConnect(void) {
    if (!AVEnabled()) { AVLog(@"connect skipped enabled=0"); return; }
    if (sBusy) { AVLog(@"connect skipped busy=1"); return; }
    sBusy = YES;
    NSString *name = AVSelectedVPN();
    Class managerClass = objc_getClass("NEConfigurationManager");
    Class connectionClass = objc_getClass("NEVPNConnection");
    if (!managerClass || !connectionClass) { AVLog(@"connect failed missing-class"); AVFinish(); return; }
    id manager = AVSend(managerClass, @"sharedManager");
    SEL loadSel = sel_registerName("loadConfigurationsWithCompletionQueue:handler:");
    SEL makeSel = sel_registerName("createConnectionForEnabledEnterpriseConfigurationWithName:");
    if (!manager || ![manager respondsToSelector:loadSel] || ![connectionClass respondsToSelector:makeSel]) {
        AVLog(@"connect failed missing-method"); AVFinish(); return;
    }
    void (^completion)(NSArray *, NSError *) = ^(NSArray *configs, NSError *error) {
        if (error) { AVLog([NSString stringWithFormat:@"connect load-error code=%ld", (long)error.code]); AVFinish(); return; }
        BOOL found = NO;
        for (id config in configs) {
            id configName = AVSend(config, @"name");
            if ([configName isEqual:name]) { found = YES; break; }
        }
        if (!found) { AVLog([NSString stringWithFormat:@"connect profile-not-found name=%@", name]); AVFinish(); return; }
        sConnection = ((id (*)(id, SEL, id))objc_msgSend)(connectionClass, makeSel, name);
        if (!sConnection) { AVLog([NSString stringWithFormat:@"connect create-failed name=%@", name]); AVFinish(); return; }
        NSError *startError = nil;
        SEL startSel = sel_registerName("startVPNTunnelAndReturnError:");
        BOOL ok = NO;
        if ([sConnection respondsToSelector:startSel])
            ok = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(sConnection, startSel, &startError);
        AVLog([NSString stringWithFormat:@"connect name=%@ result=%d error=%ld", name, ok, (long)startError.code]);
        AVFinish();
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(manager, loadSel, dispatch_get_main_queue(), completion);
}

static void AVDisconnect(void) {
    if (sBusy) { AVLog(@"disconnect skipped busy=1"); return; }
    sBusy = YES;
    if (!sConnection) {
        Class connectionClass = objc_getClass("NEVPNConnection");
        SEL makeSel = sel_registerName("createConnectionForEnabledEnterpriseConfigurationWithName:");
        if (connectionClass && [connectionClass respondsToSelector:makeSel])
            sConnection = ((id (*)(id, SEL, id))objc_msgSend)(connectionClass, makeSel, AVSelectedVPN());
    }
    SEL stopSel = sel_registerName("stopVPNTunnel");
    if (sConnection && [sConnection respondsToSelector:stopSel]) {
        ((void (*)(id, SEL))objc_msgSend)(sConnection, stopSel);
        AVLog([NSString stringWithFormat:@"disconnect name=%@ result=sent", AVSelectedVPN()]);
    } else {
        AVLog(@"disconnect failed no-connection");
    }
    AVFinish();
}

static void AVAutoEvaluateForeground(void) {
    if (!AVEnabled()) return;
    NSString *bundle = AVCurrentForegroundBundle();
    if ([bundle isEqualToString:sLastForegroundBundle]) return;
    sLastForegroundBundle = [bundle copy];

    if (bundle.length && ![bundle isEqualToString:@"com.apple.Preferences"] &&
        ![bundle isEqualToString:@"com.apple.springboard"]) {
        CFPreferencesSetAppValue(CFSTR("lastForegroundApp"), (__bridge CFStringRef)bundle, (__bridge CFStringRef)kAVDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kAVDomain);
    }

    NSString *need = AVPref(@"needVPNApps", @"");
    NSString *noNeed = AVPref(@"noNeedVPNApps", @"");
    if (AVListContains(need, bundle)) {
        AVLog([NSString stringWithFormat:@"auto app-need bundle=%@", bundle]);
        AVConnect();
    } else if (AVListContains(noNeed, bundle)) {
        AVLog([NSString stringWithFormat:@"auto app-no-need bundle=%@", bundle]);
        AVDisconnect();
    } else if (!bundle.length && [AVPref(@"turnOffOnSpringBoard", @NO) boolValue]) {
        AVLog(@"auto home disconnect");
        AVDisconnect();
    }
}

static void AVForceScanNow(void) {
    NSString *enabled = AVEnabled() ? @"1" : @"0";
    NSString *bundle = AVCurrentForegroundBundle();
    AVLog([NSString stringWithFormat:@"manual-scan enabled=%@ fg=%@", enabled, bundle ?: @"(none)"]);
}

static void AVLockStateChanged(int token) {
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
    if (state && AVEnabled() && [AVPref(@"turnOffWhenLocked", @NO) boolValue]) {
        AVLog(@"auto lock disconnect");
        AVDisconnect();
    }
}

static void AVStartAutomaticRules(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), 1500 * NSEC_PER_MSEC, 250 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{ AVAutoEvaluateForeground(); });
        dispatch_resume(timer);

        notify_register_dispatch("com.apple.springboard.lockstate", &sLockToken, dispatch_get_main_queue(), ^(int token) {
            AVLockStateChanged(token);
        });
        AVLog(@"automatic rules started interval=1500ms");
    });
}

static void AVNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    NSString *notification = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([notification isEqualToString:@"com.15set.autovpncontrol.connect"]) AVConnect();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.disconnect"]) AVDisconnect();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.scan"]) AVForceScanNow();
    });
}

__attribute__((constructor)) static void AutoVPNControlInit(void) {
    NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
    if (![bundle isEqualToString:@"com.apple.springboard"]) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.connect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.disconnect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.scan"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    AVStartAutomaticRules();
    AVLog(@"loaded springboard");
}
