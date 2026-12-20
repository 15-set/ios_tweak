#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <notify.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <signal.h>

static NSString * const kAVDomain = @"com.15set.autovpncontrol";
static NSString * const kAVDefaultVPN = @"LightXtreme VPN";
static NSString * const kAVLogPath = @"/var/mobile/Library/Preferences/com.15set.autovpncontrol.log";
static NSString * const kAVBuild = @"0.3.1";

static id sConnection = nil;
static BOOL sBusy = NO;
static BOOL sLocked = NO;
static BOOL sConnectedByUs = NO;
static NSString *sLastSignature = nil;
static NSString *sLastScanSignature = nil;
static NSString *sActiveNeedApp = nil;
static int sLockToken = 0;
static dispatch_source_t sTimer = nil;

static void AVLog(NSString *line) {
    NSString *text = [line stringByAppendingString:@"\n"];
    NSUInteger limit = 256 * 1024;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kAVLogPath error:NULL];
    if (attrs && [attrs fileSize] > limit) {
        [[NSFileManager defaultManager] removeItemAtPath:kAVLogPath error:NULL];
    }
    int fd = open(kAVLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) {
        write(fd, text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        close(fd);
    }
}

static id AVPref(NSString *key, id fallback) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kAVDomain);
    if (!value) return fallback;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result ?: fallback;
}

static BOOL AVFlag(NSString *key) {
    return [AVPref(key, @NO) boolValue];
}

static BOOL AVEnabled(void) {
    return AVFlag(@"enabled");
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

static BOOL AVBoolSend(id receiver, NSString *selectorName) {
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (!receiver || ![receiver respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(receiver, sel);
}

static BOOL AVListContains(NSString *list, NSString *bundle) {
    if (!bundle.length || ![list isKindOfClass:[NSString class]]) return NO;
    for (NSString *item in [list componentsSeparatedByString:@","]) {
        NSString *trim = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length && [trim isEqualToString:bundle]) return YES;
    }
    return NO;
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
        AVLog(@"connect failed missing-method");
        AVFinish();
        return;
    }
    void (^completion)(NSArray *, NSError *) = ^(NSArray *configs, NSError *error) {
        if (error) {
            AVLog([NSString stringWithFormat:@"connect load-error code=%ld", (long)error.code]);
            AVFinish();
            return;
        }
        BOOL found = NO;
        for (id config in configs) {
            id configName = AVSend(config, @"name");
            if ([configName isEqual:name]) { found = YES; break; }
        }
        if (!found) {
            AVLog([NSString stringWithFormat:@"connect profile-not-found name=%@", name]);
            AVFinish();
            return;
        }
        sConnection = ((id (*)(id, SEL, id))objc_msgSend)(connectionClass, makeSel, name);
        if (!sConnection) {
            AVLog([NSString stringWithFormat:@"connect create-failed name=%@", name]);
            AVFinish();
            return;
        }
        NSError *startError = nil;
        SEL startSel = sel_registerName("startVPNTunnelAndReturnError:");
        BOOL ok = NO;
        if ([sConnection respondsToSelector:startSel])
            ok = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(sConnection, startSel, &startError);
        if (ok) sConnectedByUs = YES;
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
        sConnectedByUs = NO;
        AVLog([NSString stringWithFormat:@"disconnect name=%@ result=sent", AVSelectedVPN()]);
    } else {
        AVLog(@"disconnect failed no-connection");
    }
    AVFinish();
}

static BOOL AVMediaPlaying(void) {
    Class mediaClass = objc_getClass("SBMediaController");
    if (!mediaClass) return NO;
    id controller = AVSend(mediaClass, @"sharedInstance");
    if (!controller) return NO;
    if (AVBoolSend(controller, @"isPlaying")) return YES;
    id player = AVSend(controller, @"nowPlayingApplication");
    (void)player;
    return NO;
}

static NSArray *AVForegroundBundles(void) {
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    NSArray *apps = AVSend(controller, @"allApplications");
    NSMutableArray *observed = [NSMutableArray array];
    NSMutableArray *foregrounds = [NSMutableArray array];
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
        if (isForeground) [foregrounds addObject:bundle];
    }
    if (!sLastScanSignature || YES) {
        NSString *signature = [NSString stringWithFormat:@"apps=%lu fg=%@", (unsigned long)appCount, [foregrounds componentsJoinedByString:@"|"]];
        if (![signature isEqualToString:sLastScanSignature]) {
            sLastScanSignature = [signature copy];
        }
    }
    return foregrounds;
}

static BOOL AVAppRunning(NSString *bundle) {
    if (!bundle.length) return NO;
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    if (!controller) return NO;
    SEL sel = sel_registerName("applicationWithBundleIdentifier:");
    if (![controller respondsToSelector:sel]) return NO;
    id app = ((id (*)(id, SEL, id))objc_msgSend)(controller, sel, bundle);
    if (!app) return NO;
    id state = AVSend(app, @"processState");
    return AVBoolSend(state, @"isRunning");
}

static NSString *AVCurrentSSID(void) {
    static void *(*copySupported)(void) = NULL;
    static CFDictionaryRef (*copyInfo)(CFStringRef) = NULL;
    if (!copySupported || !copyInfo) {
        void *handle = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY);
        if (!handle) return nil;
        copySupported = (void *(*)(void))dlsym(handle, "CNCopySupportedInterfaces");
        copyInfo = (CFDictionaryRef (*)(CFStringRef))dlsym(handle, "CNCopyCurrentNetworkInfo");
        if (!copySupported || !copyInfo) return nil;
    }
    NSArray *interfaces = (__bridge_transfer NSArray *)copySupported();
    for (NSString *interface in interfaces) {
        NSDictionary *info = (__bridge_transfer NSDictionary *)copyInfo((__bridge CFStringRef)interface);
        NSString *ssid = info[@"SSID"];
        if (ssid.length) return ssid;
    }
    return nil;
}

static BOOL AVWiFiDisabled(void) {
    NSString *configured = AVPref(@"disabledWiFiNetworks", @"");
    if (![configured isKindOfClass:[NSString class]] || !configured.length) return NO;
    static NSString *cachedSSID = nil;
    static NSTimeInterval cachedAt = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (cachedAt && (now - cachedAt) < 20.0) return AVListContains(configured, cachedSSID ?: @"");
    NSString *ssid = AVCurrentSSID();
    cachedSSID = [ssid copy];
    cachedAt = now;
    return AVListContains(configured, ssid ?: @"");
}

static void AVAutoEvaluateForeground(void) {
    if (!AVEnabled()) return;
    NSArray *foregrounds = AVForegroundBundles();
    NSString *signature = [foregrounds componentsJoinedByString:@"|"];
    BOOL changed = ![signature isEqualToString:sLastSignature];
    if (changed) sLastSignature = [signature copy];

    NSString *remember = nil;
    for (NSString *candidate in foregrounds) {
        if (![candidate isEqualToString:@"com.apple.Preferences"] &&
            ![candidate isEqualToString:@"com.apple.springboard"]) {
            remember = candidate;
            break;
        }
    }
    if (remember) {
        CFPreferencesSetAppValue(CFSTR("lastForegroundApp"), (__bridge CFStringRef)remember, (__bridge CFStringRef)kAVDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kAVDomain);
    }

    if (AVWiFiDisabled()) {
        if (changed) AVLog(@"auto wifi-disabled");
        if (sConnectedByUs) AVDisconnect();
        return;
    }

    NSString *need = AVPref(@"needVPNApps", @"");
    NSString *noNeed = AVPref(@"noNeedVPNApps", @"");
    NSString *needHit = nil, *noNeedHit = nil;
    for (NSString *candidate in foregrounds) {
        if (!needHit && AVListContains(need, candidate)) needHit = candidate;
        if (!noNeedHit && AVListContains(noNeed, candidate)) noNeedHit = candidate;
    }

    if (needHit) {
        sActiveNeedApp = [needHit copy];
        if (changed) {
            AVLog([NSString stringWithFormat:@"auto app-need bundle=%@", needHit]);
            AVConnect();
        }
        return;
    }
    if (noNeedHit) {
        if (changed) {
            AVLog([NSString stringWithFormat:@"auto app-no-need bundle=%@", noNeedHit]);
            AVDisconnect();
        }
        return;
    }

    if (!foregrounds.count) {
        if (sActiveNeedApp && AVAppRunning(sActiveNeedApp)) return;
        if (AVFlag(@"holdWhenPlaying") && AVMediaPlaying()) {
            if (changed) AVLog(@"auto home hold-playing");
            return;
        }
        if (AVFlag(@"turnOffOnHome") && changed) {
            AVLog(@"auto home disconnect");
            AVDisconnect();
        }
        sActiveNeedApp = nil;
    }
}

static void AVCheckDeletedNeedApp(void) {
    if (!AVEnabled() || !sActiveNeedApp) return;
    if (AVAppRunning(sActiveNeedApp)) return;
    if (AVFlag(@"turnOffWhenDeleted")) {
        AVLog([NSString stringWithFormat:@"auto deleted bundle=%@", sActiveNeedApp]);
        AVDisconnect();
    }
    sActiveNeedApp = nil;
}

static NSArray *AVInstalledAppList(void) {
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    NSArray *apps = AVSend(controller, @"allApplications");
    NSMutableArray *list = [NSMutableArray array];
    for (id app in apps) {
        NSString *bundle = AVSend(app, @"bundleIdentifier");
        if (![bundle isKindOfClass:[NSString class]] || !bundle.length) continue;
        if ([bundle hasPrefix:@"com.apple."]) continue;
        NSString *name = nil;
        SEL nameSel = sel_registerName("displayName");
        if ([app respondsToSelector:nameSel])
            name = ((id (*)(id, SEL))objc_msgSend)(app, nameSel);
        if (![name isKindOfClass:[NSString class]] || !name.length) name = bundle;
        [list addObject:@{@"id": bundle, @"name": name}];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return list;
}

static void AVRefreshAppList(void) {
    NSArray *list = AVInstalledAppList();
    if (!list) list = @[];
    CFPreferencesSetAppValue(CFSTR("installedApps"), (__bridge CFPropertyListRef)list, (__bridge CFStringRef)kAVDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVDomain);
    AVLog([NSString stringWithFormat:@"app-list refreshed count=%lu", (unsigned long)list.count]);
}

static void AVForceScanNow(void) {
    NSArray *foregrounds = AVForegroundBundles();
    NSString *list = foregrounds.count ? [foregrounds componentsJoinedByString:@"|"] : @"(none)";
    AVLog([NSString stringWithFormat:@"manual-scan enabled=%@ fg=%@", AVEnabled() ? @"1" : @"0", list]);
}

static void AVLockStateChanged(int token) {
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
    BOOL wasLocked = sLocked;
    sLocked = (state != 0);
    if (sLocked && !wasLocked && AVEnabled() && AVFlag(@"turnOffWhenLocked")) {
        AVLog(@"auto lock disconnect");
        AVDisconnect();
    }
}

static void AVStartAutomaticRules(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(sTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), 2 * NSEC_PER_SEC, 500 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(sTimer, ^{
            if (sLocked) return;
            AVAutoEvaluateForeground();
            AVCheckDeletedNeedApp();
        });
        dispatch_resume(sTimer);

        notify_register_dispatch("com.apple.springboard.lockstate", &sLockToken, dispatch_get_main_queue(), ^(int token) {
            AVLockStateChanged(token);
        });
        AVLog([NSString stringWithFormat:@"automatic rules started interval=2000ms build=%@", kAVBuild]);
    });
}

static void AVRespring(void) {
    AVLog(@"respring requested");
    kill(getpid(), SIGKILL);
}

static void AVNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    NSString *notification = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([notification isEqualToString:@"com.15set.autovpncontrol.connect"]) AVConnect();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.disconnect"]) AVDisconnect();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.scan"]) AVForceScanNow();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.refreshapps"]) AVRefreshAppList();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.respring"]) AVRespring();
    });
}

__attribute__((constructor)) static void AutoVPNControlInit(void) {
    NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
    if (![bundle isEqualToString:@"com.apple.springboard"]) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.connect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.disconnect"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.scan"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.respring"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(center, NULL, AVNotify, CFSTR("com.15set.autovpncontrol.refreshapps"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    AVStartAutomaticRules();
    AVLog([NSString stringWithFormat:@"loaded springboard build=%@ enabled=%@", kAVBuild, AVEnabled() ? @"1" : @"0"]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            AVRefreshAppList();
        }
    });
    if (AVEnabled() && AVFlag(@"turnOnAfterRespring")) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            AVLog(@"auto respring connect");
            AVConnect();
        });
    }
}
