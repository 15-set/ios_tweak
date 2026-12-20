#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>

static NSString * const kAVDomain = @"com.15set.autovpncontrol";
static NSString * const kAVDefaultVPN = @"LightXtreme VPN";
static NSString * const kAVLogPath = @"/var/mobile/Library/Preferences/com.15set.autovpncontrol.log";
static id sConnection = nil;
static BOOL sBusy = NO;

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

static void AVNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    NSString *notification = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([notification isEqualToString:@"com.15set.autovpncontrol.connect"]) AVConnect();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.disconnect"]) AVDisconnect();
    });
}

__attribute__((constructor)) static void AutoVPNControlInit(void) {
    NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
    if (![bundle isEqualToString:@"com.apple.springboard"]) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.connect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.disconnect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    AVLog(@"loaded springboard");
}
