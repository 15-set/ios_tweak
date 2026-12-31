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
static NSString * const kAVBuild = @"0.4.35-buffer";

/* NEVPNStatus */
enum {
    kAVStatusInvalid = 0,
    kAVStatusDisconnected = 1,
    kAVStatusConnecting = 2,
    kAVStatusConnected = 3,
    kAVStatusReasserting = 4,
    kAVStatusDisconnecting = 5
};

static id sConnection = nil;
static NSString *sConnectionName = nil;
static id sStatusObserver = nil;
static BOOL sBusy = NO;
static NSTimeInterval sBusyAt = 0;
static BOOL sLocked = NO;
static BOOL sConnectedByUs = NO;
static BOOL sLastEnabled = NO;
static NSString *sLastSelected = nil;
static NSString *sLastSignature = nil;
static NSString *sActiveNeedApp = nil;
static NSString *sBoundVPN = nil;
static BOOL sRestoredWatch = NO;
static BOOL sObservedLive = NO;
static BOOL sObservedCard = NO;
static int sLastExitSample = -1;
static int sActiveGoneTicks = 0;
static NSTimeInterval sActiveGoneSince = 0;
static int sLockToken = 0;
static NSMutableArray *sLogTail = nil;
static NSString *sLastStatusText = nil;
static NSString *sLastRemembered = nil;
static NSMutableDictionary *sConnectionCache = nil;
static NSArray *sVPNNames = nil;
static NSMutableDictionary *sConfigIDsByName = nil;
static NSMutableDictionary *sSessionRequestedAt = nil;
static NSMutableDictionary *sAltSessionTried = nil;
static NSMutableDictionary *sManagerByName = nil;
static NSTimeInterval sManagerCollectAt = 0;
static NSMutableDictionary *sScanStatusByName = nil;
static NSTimeInterval sVPNNamesAt = 0;
static NSTimeInterval sAppsAt = 0;
static NSTimeInterval sLastConnectTry = 0;
static NSString *sLastSSID = nil;
static NSTimeInterval sSSIDAt = 0;
static dispatch_source_t sTimerKeepAlive = nil;
static BOOL sWasConnectedBeforeRespring = NO;
static NSString *sPriorOwnedVPN = nil;
static BOOL sStartupStateDecided = NO;
static BOOL sRespringRetryScheduled = NO;
static BOOL sRespringRecoveryLock = NO;
static NSString *sRespringTargetVPN = nil;
static NSUInteger sRespringRetryAttempt = 0;
static long sLastObservedStatus = -1;
static NSTimeInterval sLastManagerScanAt = 0;
static NSTimeInterval sLastManagerScanLogAt = 0;
static NSTimeInterval sTickInterval = 2.0;
static NSTimeInterval sLastSSIDRefreshAt = 0;
static NSTimeInterval sFastUntil = 0;
static unsigned sFrontEpoch = 0;
static void AVApplyTickSchedule(void);
static void AVAttemptRespringRestore(void);

static void AVLog(NSString *line) {
    /* 0.4.22: 复用时间戳格式化器，避免每条日志创建 NSDateFormatter（全在主队列调用）。 */
    static NSDateFormatter *sLogFormatter = nil;
    if (!sLogFormatter) {
        sLogFormatter = [[NSDateFormatter alloc] init];
        sLogFormatter.dateFormat = @"HH:mm:ss";
    }
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@", [sLogFormatter stringFromDate:[NSDate date]], line];
    if (!sLogTail) sLogTail = [NSMutableArray array];
    [sLogTail addObject:stamped];
    while (sLogTail.count > 150) [sLogTail removeObjectAtIndex:0];

    NSString *text = [stamped stringByAppendingString:@"\n"];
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

static void AVWritePref(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kAVDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kAVDomain);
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

static BOOL AVFlagDefault(NSString *key, BOOL fallback) {
    id value = AVPref(key, nil);
    if (!value) return fallback;
    return [value boolValue];
}

static BOOL AVEnabled(void) {
    return AVFlag(@"enabled");
}

static NSString *AVRecentConnectedVPN(void) {
    id value = AVPref(@"lastConnectedVPN", @"");
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return value;
    return nil;
}


static NSString *AVSelectedVPN(void) {
    if (sRespringRecoveryLock && sRespringTargetVPN.length) return sRespringTargetVPN;
    NSString *recent = AVRecentConnectedVPN();
    return recent.length ? recent : kAVDefaultVPN;
}

/* 记录最近观察到的系统连接动作，不把 API 接受请求当作已连接。 */
static void AVWriteRecentVPN(NSString *name, NSString *reason) {
    if (![name isKindOfClass:[NSString class]] || !name.length) return;
    if (sRespringRecoveryLock && sRespringTargetVPN.length &&
        ![name isEqualToString:sRespringTargetVPN]) {
        AVLog([NSString stringWithFormat:@"auto-match ignored during respring recovery name=%@ locked=%@",
               name, sRespringTargetVPN]);
        return;
    }
    NSString *recent = AVRecentConnectedVPN();
    if ([name isEqualToString:recent ?: @""]) return;
    AVWritePref(@"lastConnectedVPN", name);
    AVLog([NSString stringWithFormat:@"auto-match recent-vpn=%@ (%@, previous=%@)",
           name, reason, recent ?: @"(none)"]);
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

static long AVConnectionStatus(id connection) {
    if (!connection) return kAVStatusInvalid;
    SEL sel = sel_registerName("status");
    if (![connection respondsToSelector:sel]) return kAVStatusInvalid;
    return ((long (*)(id, SEL))objc_msgSend)(connection, sel);
}

static BOOL AVStatusActive(long status) {
    return status == kAVStatusConnecting || status == kAVStatusConnected || status == kAVStatusReasserting;
}

static NSString *AVStatusLabel(long status) {
    switch (status) {
        case kAVStatusDisconnected: return @"未连接";
        case kAVStatusConnecting: return @"正在连接";
        case kAVStatusConnected: return @"已连接";
        case kAVStatusReasserting: return @"重连中";
        case kAVStatusDisconnecting: return @"正在断开";
        default: return @"未配置/无效";
    }
}

/* connfix1: iOS 15.3.1 私有头文件实证
 * NEVPNConnection: initHeadlessWithName: 只设置 configurationName，_session 未建立时
 * status 恒为 Invalid(0)，直接 startVPNTunnelAndReturnError: 必报 NEVPNErrorConfigurationInvalid(1)。
 * 必须先通过 createSessionWithConfigurationIdentifier:forceInfoFetch:completionHandler:
 * 建立到 nehd 的会话，status 才会变成 Disconnected(1)，之后 startVPNTunnelAndReturnError:
 * 才能从冷启动拉起隧道。注意 iOS 15.3.1 启动早期 ne_session 未就绪时绝不能调用
 * updateSessionInfoForce:withCompletionHandler:，会在 ne_session_get_info_with_parameters
 * 解引用 NULL+0x28 导致 SpringBoard SIGSEGV（SpringBoard-2026-12-24-211443.ips 实证）。 */

static long AVLongProp(id obj, NSString *selName) {
    SEL sel = sel_registerName(selName.UTF8String);
    if (!obj || ![obj respondsToSelector:sel]) return -1;
    return ((long long (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL AVBoolProp(id obj, NSString *selName) {
    SEL sel = sel_registerName(selName.UTF8String);
    if (!obj || ![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void AVLogConnDiag(NSString *name, id connection, long errCode) {
    id manager = AVSend(connection, @"manager");
    AVLog([NSString stringWithFormat:@"vpn conn diag name=%@ err=%ld status=%ld initialized=%d installed=%d sessionType=%ld hasManager=%d",
           name, errCode, AVConnectionStatus(connection),
           AVBoolProp(connection, @"initialized") ? 1 : 0,
           AVBoolProp(connection, @"installed") ? 1 : 0,
           AVLongProp(connection, @"sessionType"),
           manager ? 1 : 0]);
}

/* manager2: 只读系统 +[NEVPNManager loadedManagers]（iOS 15.3.1 私有头文件确认存在），
   绝不在 ctor 调用、绝不主动 loadFromPreferences、绝不对系统连接调会话初始化。 */
static void AVCollectSystemManager(id mgr) {
    if (!mgr) return;
    if (![mgr respondsToSelector:sel_registerName("configuration")] ||
        ![mgr respondsToSelector:sel_registerName("connection")]) return;
    id cfg = AVSend(mgr, @"configuration");
    NSString *name = AVSend(cfg, @"name");
    if (![name isKindOfClass:[NSString class]] || !name.length) return;
    if (!sManagerByName) sManagerByName = [NSMutableDictionary dictionary];
    if (sManagerByName.count >= 32 && !sManagerByName[name]) return;
    sManagerByName[name] = mgr;
}

static void AVLogLoadedManagers(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if ((now - sManagerCollectAt) < 8.0) return;
    sManagerCollectAt = now;
    Class managerClass = objc_getClass("NEVPNManager");
    SEL sel = sel_registerName("loadedManagers");
    if (!managerClass || ![managerClass respondsToSelector:sel]) {
        AVLog(@"loaded-managers unavailable");
        return;
    }
    id list = ((id (*)(id, SEL))objc_msgSend)(managerClass, sel);
    NSMutableArray *items = [NSMutableArray array];
    NSString *kind = @"nil";
    NSUInteger total = 0;
    if ([list isKindOfClass:[NSDictionary class]]) {
        kind = @"dict";
        NSDictionary *dict = (NSDictionary *)list;
        total = dict.count;
        for (id key in dict) {
            id mgr = [dict objectForKey:key];
            AVCollectSystemManager(mgr);
            id cfg = AVSend(mgr, @"configuration");
            NSString *cname = AVSend(cfg, @"name");
            long status = AVConnectionStatus(AVSend(mgr, @"connection"));
            [items addObject:[NSString stringWithFormat:@"%@:%ld",
                              [cname isKindOfClass:[NSString class]] ? cname : @"(unnamed)", status]];
        }
    } else if ([list isKindOfClass:[NSArray class]]) {
        kind = @"array";
        NSArray *arr = (NSArray *)list;
        total = arr.count;
        for (id mgr in arr) {
            AVCollectSystemManager(mgr);
            id cfg = AVSend(mgr, @"configuration");
            NSString *cname = AVSend(cfg, @"name");
            long status = AVConnectionStatus(AVSend(mgr, @"connection"));
            [items addObject:[NSString stringWithFormat:@"%@:%ld",
                              [cname isKindOfClass:[NSString class]] ? cname : @"(unnamed)", status]];
        }
    }
    AVLog([NSString stringWithFormat:@"loaded-managers type=%@ count=%lu cached=%lu detail=%@",
           kind, (unsigned long)total, (unsigned long)sManagerByName.count,
           [items componentsJoinedByString:@", "]]);
}

/* 返回实际调用的方法名，便于日志定位；NO 表示没有可用会话初始化方法。 */
static NSString *AVInitHeadlessSession(id connection, NSString *name, BOOL alternate) {
    if (!connection || !name.length) return nil;
    /* manager2: 系统 manager 绑定连接绝不调私有会话初始化（0.4.16 安全模式根因） */
    if (AVSend(connection, @"manager") || AVSend(connection, @"weakmanager")) return nil;
    if (!sAltSessionTried) sAltSessionTried = [NSMutableDictionary dictionary];
    if (alternate) {
        if (sAltSessionTried[name]) return nil;
        if (sAltSessionTried.count > 32) [sAltSessionTried removeAllObjects];
        sAltSessionTried[name] = @YES;
    }

    __weak id weakConn = connection;
    void (^sessionCB)(void) = ^{
        id c = weakConn;
        if (!c) return;
        AVLog([NSString stringWithFormat:@"vpn session cb name=%@ state=%ld", name, AVConnectionStatus(c)]);
    };

    /* connsafe2: 仅当已从 NEConfigurationManager 拿到真实 identifier 时，
       才走真机已验证安全的 createSessionWithConfigurationIdentifier:；
       彻底移除 updateSessionInfoForce: / reload 回落，杜绝启动早期空 ne_session 崩溃。 */
    id ident = sConfigIDsByName[name];
    SEL createSel = sel_registerName("createSessionWithConfigurationIdentifier:forceInfoFetch:completionHandler:");
    NSString *method = nil;

    if (ident && [connection respondsToSelector:createSel]) {
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(connection, createSel, ident, YES, sessionCB);
        method = @"createSessionWithConfigurationIdentifier";
    }
    if (method.length) {
        if (!sSessionRequestedAt) sSessionRequestedAt = [NSMutableDictionary dictionary];
        sSessionRequestedAt[name] = @([NSDate date].timeIntervalSince1970);
        AVLog([NSString stringWithFormat:@"vpn session init %@ name=%@ ident=%d state=%ld",
               method, name, ident ? 1 : 0, AVConnectionStatus(connection)]);
    }
    return method;
}

static id AVCreateConnection(NSString *name) {
    /* manager2: 优先复用系统 +loadedManagers 中与设置页同源的 manager.connection；
       只读、不加载偏好、不初始化会话，拿不到时才回落已验证的 headless 路径。 */
    AVLogLoadedManagers();
    if (name.length) {
        id sysMgr = sManagerByName[name];
        id sysConn = sysMgr ? AVSend(sysMgr, @"connection") : nil;
        if (sysConn && AVConnectionStatus(sysConn) != kAVStatusInvalid) {
            AVLog([NSString stringWithFormat:@"vpn manager connection name=%@ state=%ld source=manager",
                   name, AVConnectionStatus(sysConn)]);
            return sysConn;
        }
    }
    Class connectionClass = objc_getClass("NEVPNConnection");
    if (!connectionClass) return nil;
    id headless = nil;
    SEL headlessSel = sel_registerName("initHeadlessWithName:");
    if ([connectionClass instancesRespondToSelector:headlessSel]) {
        id allocated = ((id (*)(id, SEL))objc_msgSend)(connectionClass, sel_registerName("alloc"));
        headless = ((id (*)(id, SEL, id))objc_msgSend)(allocated, headlessSel, name);
        if (headless && AVConnectionStatus(headless) == kAVStatusInvalid) {
            AVInitHeadlessSession(headless, name, NO);
        }
        if (headless) return headless;
    }
    SEL makeSel = sel_registerName("createConnectionForEnabledEnterpriseConfigurationWithName:");
    if (![connectionClass respondsToSelector:makeSel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(connectionClass, makeSel, name);
}

static BOOL AVTryBegin(void) {
    if (sBusy) return NO;
    sBusy = YES;
    sBusyAt = [NSDate date].timeIntervalSince1970;
    return YES;
}

static void AVFinish(void) {
    sBusy = NO;
    sBusyAt = 0;
}

static void AVUpdateStatusPref(void) {
    NSString *label = AVStatusLabel(sConnection ? AVConnectionStatus(sConnection) : kAVStatusDisconnected);
    NSString *text = [NSString stringWithFormat:@"%@（%@）", label, AVSelectedVPN()];
    if (![text isEqualToString:sLastStatusText ?: @""]) {
        sLastStatusText = [text copy];
        AVWritePref(@"vpnStatusText", text);
    }
}

// Playback history belongs to one automatic app/VPN binding only.
static double sPlayedAt, sSilentSince;
static BOOL sHeldHome;
static void AVResetPlayback(void) {
    sHeldHome = NO;
    sPlayedAt = sSilentSince = 0;
}
static int AVGraceSeconds(int value) {
    return (value == 15 || value == 60) ? value : 30;
}
// 0 normal handling, 1 retain, 2 expired. A silent sample never renews the window.
static int AVBufferDecision(BOOL home, BOOL returned, BOOL playing, double now, int limit) {
    if (playing) { sPlayedAt = now; sSilentSince = 0; }
    else if (sPlayedAt && !sSilentSince) sSilentSince = now;
    if (!home) { sHeldHome = NO; return 0; }
    if (!sHeldHome && (!returned || !sPlayedAt)) return 0;
    if (!playing && now - sSilentSince >= limit) { AVResetPlayback(); return 2; }
    sHeldHome = YES;
    return 1;
}

static void AVClearWatch(void) {
    AVResetPlayback();
    if (sBoundVPN || AVPref(@"appVPNWatch", nil)) AVWritePref(@"appVPNWatch", nil);
    sBoundVPN = nil;
    sRestoredWatch = sObservedLive = sObservedCard = NO;
    sActiveNeedApp = nil;
    sActiveGoneTicks = 0; sActiveGoneSince = 0;
}

static BOOL AVWatchEligible(BOOL owned, BOOL sameProfile, BOOL listed) {
    return owned && sameProfile && listed;
}

static void AVBindWatch(NSString *bundle, BOOL restored) {
    if (!bundle.length || !sConnectionName.length || !sConnectedByUs) return;
    AVResetPlayback();
    sActiveNeedApp = [bundle copy];
    sBoundVPN = [sConnectionName copy];
    sRestoredWatch = restored;
    sObservedCard = NO; sObservedLive = !restored;
    sLastExitSample = -1;
    sActiveGoneTicks = 0; sActiveGoneSince = 0;
    if (!restored) AVWritePref(@"appVPNWatch", @{@"vpn":sBoundVPN, @"app":sActiveNeedApp});
    AVLog([NSString stringWithFormat:@"app-watch %@ bundle=%@ vpn=%@", restored ? @"restored" : @"bound", bundle, sBoundVPN]);
}

static void AVResumeWatch(void) {
    if (sBoundVPN || !sConnectedByUs || ![sConnectionName isEqualToString:sPriorOwnedVPN]) return;
    id pair = AVPref(@"appVPNWatch", nil);
    if (![pair isKindOfClass:[NSDictionary class]]) return;
    NSString *bundle = pair[@"app"];
    if (![bundle isKindOfClass:[NSString class]] ||
        !AVWatchEligible(sConnectedByUs, [sConnectionName isEqual:pair[@"vpn"]] &&
                         [sConnectionName isEqual:AVSelectedVPN()], AVListContains(AVPref(@"needVPNApps", @""), bundle))) return;
    if (sActiveNeedApp.length && ![sActiveNeedApp isEqual:bundle]) AVBindWatch(sActiveNeedApp, NO);
    else AVBindWatch(bundle, YES);
}

static void AVRecordConnectionState(long status) {
    if (!sStartupStateDecided) return;
    BOOL connected = AVStatusActive(status);
    if (status == kAVStatusDisconnected && sBoundVPN && !sWasConnectedBeforeRespring) AVClearWatch();
    // Empty or legacy ownership is protected, never inferred from a restore request.
    NSString *owner = (connected && sConnectedByUs) ? (sConnectionName ?: @"") : @"";
    if (![owner isEqual:AVPref(@"lastOwnedVPN", @"")]) AVWritePref(@"lastOwnedVPN", owner);
    BOOL stored = [AVPref(@"lastVPNWasConnected", @NO) boolValue];
    if (connected != stored) {
        AVWritePref(@"lastVPNWasConnected", @(connected));
        AVLog([NSString stringWithFormat:@"record lastVPNWasConnected=%d", connected ? 1 : 0]);
    }
}

static void AVHandleStatusChange(long status) {
    AVLog([NSString stringWithFormat:@"status-change state=%ld(%@) our=%d name=%@",
           status, AVStatusLabel(status), sConnectedByUs ? 1 : 0, AVSelectedVPN()]);
    AVRecordConnectionState(status);
    if (status == kAVStatusDisconnected && sConnectedByUs) {
        AVLog(@"connection ended unexpectedly or failed; clearing ownership");
        sConnectedByUs = NO;
    }
    AVUpdateStatusPref();
}

static void AVEndRestore(void) {
    sWasConnectedBeforeRespring = NO;
    sRespringRecoveryLock = NO;
    sRespringTargetVPN = nil;
    sStartupStateDecided = YES;
}

// The device can report only 1 -> 2 -> 1 even when started from Settings.
// A first scan is a baseline, not a user action. 2 -> 3 is the same attempt.
static BOOL AVNewStart(long prev, long status, BOOL notification) {
    if (status != kAVStatusConnecting && status != kAVStatusConnected) return NO;
    return prev == kAVStatusDisconnected || prev == kAVStatusInvalid ||
           prev == kAVStatusDisconnecting || (prev < 0 && notification);
}

static void AVFollowStart(NSString *name, NSString *source) {
    if (!name.length) return;
    if (sRespringRecoveryLock || sWasConnectedBeforeRespring) {
        AVLog([NSString stringWithFormat:@"respring-restore end old=%@ observed=%@", AVSelectedVPN(), name]);
        AVEndRestore();
    }
    AVWriteRecentVPN(name, source);
}

static void AVScanActiveVPNManagers(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    /* 0.4.21: 2.5s 轻量 status 读取；单一真相源 lastConnectedVPN 按时间序「最后操作胜出」。
       只在状态边沿（用户刚在系统/VPN App 里连上或断开）时改写真相源，静态旧连接绝不反复
       覆盖最近的操作；设置页已无手动选择，只有观察用途。 */
    /* 0.4.22: 锁屏或总开关关闭时放慢全量 status 扫描；连接边沿仍由 NEVPNStatusDidChangeNotification 即时捕获。 */
    NSTimeInterval minScanGap = (sLastEnabled && !sLocked) ? 2.5 : 6.0;
    if ((now - sLastManagerScanAt) < minScanGap) return;
    sLastManagerScanAt = now;
    if (!sVPNNames.count) return;
    if (!sConnectionCache) sConnectionCache = [NSMutableDictionary dictionary];
    if (!sScanStatusByName) sScanStatusByName = [NSMutableDictionary dictionary];
    NSMutableArray *details = [NSMutableArray array];
    NSString *candidate = nil;
    BOOL ambiguous = NO;
    BOOL sawEdge = NO;
    for (NSString *name in sVPNNames) {
        id connection = [name isEqualToString:sConnectionName] ? sConnection : sConnectionCache[name];
        if (!connection) {
            connection = AVCreateConnection(name);
            if (connection) sConnectionCache[name] = connection;
        }
        long status = AVConnectionStatus(connection);
        [details addObject:[NSString stringWithFormat:@"%@:%ld", name, status]];
        NSNumber *prevNum = sScanStatusByName[name];
        long prev = prevNum ? prevNum.longValue : -1;
        if (prev != status) {
            sScanStatusByName[name] = @(status);
            if (prevNum) {
                sawEdge = YES;
                AVLog([NSString stringWithFormat:@"system vpn edge name=%@ from=%ld to=%ld", name, prev, status]);
            }
            if (AVNewStart(prev, status, NO)) {
                if (candidate && ![candidate isEqualToString:name]) ambiguous = YES;
                candidate = name;
            }
        }
    }
    if (sScanStatusByName.count > 32) {
        NSMutableArray *stale = [NSMutableArray array];
        for (NSString *key in sScanStatusByName) {
            if (![sVPNNames containsObject:key]) [stale addObject:key];
        }
        for (NSString *key in stale) [sScanStatusByName removeObjectForKey:key];
    }
    if (ambiguous) AVLog(@"multiple VPN starts in one scan; keeping target until named event");
    else if (candidate) AVFollowStart(candidate, @"system scan");
    if ((now - sLastManagerScanLogAt) > 60.0 || sawEdge) {
        sLastManagerScanLogAt = now;
        AVLog([NSString stringWithFormat:@"recent-vpn scan configs=%lu selected=%@ recent=%@ detail=%@",
               (unsigned long)sVPNNames.count, AVSelectedVPN(), AVRecentConnectedVPN() ?: @"(none)",
               [details componentsJoinedByString:@", "]]);
    }
}

static void AVObserveStatus(void) {
    if (!sConnection) return;
    long status = AVConnectionStatus(sConnection);
    if (status == sLastObservedStatus) return;
    long previous = sLastObservedStatus;
    sLastObservedStatus = status;
    AVLog([NSString stringWithFormat:@"status-change(polled) from=%ld to=%ld(%@) our=%d name=%@",
           previous, status, AVStatusLabel(status), sConnectedByUs ? 1 : 0, AVSelectedVPN()]);
    if (status == kAVStatusDisconnected && sConnectedByUs) {
        AVLog(@"connection ended unexpectedly or failed; clearing ownership");
        sConnectedByUs = NO;
    }
    AVRecordConnectionState(status);
    AVUpdateStatusPref();
}

static id AVEnsureConnection(void) {
    NSString *name = AVSelectedVPN();
    if (sConnection && sConnectionName && [sConnectionName isEqualToString:name]) {
        long cachedStatus = AVConnectionStatus(sConnection);
        if (cachedStatus != kAVStatusInvalid) return sConnection;
        NSNumber *requestedAt = sSessionRequestedAt[name];
        if (requestedAt && ([NSDate date].timeIntervalSince1970 - requestedAt.doubleValue) < 8.0) {
            return sConnection;
        }
        AVLog([NSString stringWithFormat:@"connection invalid; recreating name=%@", name]);
    }
    if (sStatusObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:sStatusObserver];
        sStatusObserver = nil;
    }
    sConnection = nil;
    sConnectedByUs = NO;
    sLastObservedStatus = -1;
    sConnectionName = [name copy];
    id observed = sConnectionCache[name];
    sConnection = (observed && AVConnectionStatus(observed) != kAVStatusInvalid) ? observed : AVCreateConnection(name);
    if (sConnection) sConnectionCache[name] = sConnection;
    if (sConnection) {
        sStatusObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:@"NEVPNStatusDidChangeNotification"
                        object:sConnection
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        (void)note;
                        AVHandleStatusChange(AVConnectionStatus(sConnection));
                    }];
    }
    AVLog([NSString stringWithFormat:@"connection prepared name=%@ exists=%d state=%ld",
          name, sConnection ? 1 : 0, AVConnectionStatus(sConnection)]);
    return sConnection;
}

static void AVRefreshVPNList(void);

static void AVConnect(NSString *reason, BOOL requireEnabled) {
    if (requireEnabled && !AVEnabled()) {
        AVLog([NSString stringWithFormat:@"connect skipped disabled reason=%@", reason]);
        return;
    }
    if (!AVTryBegin()) {
        AVLog([NSString stringWithFormat:@"connect skipped busy reason=%@", reason]);
        return;
    }
    NSString *name = AVSelectedVPN();
    id connection = AVEnsureConnection();
    if (!connection) {
        AVLog([NSString stringWithFormat:@"connect failed no-connection name=%@ reason=%@", name, reason]);
        AVFinish();
        AVRefreshVPNList();
        return;
    }
    long status = AVConnectionStatus(connection);
    if (AVStatusActive(status)) {
        AVLog([NSString stringWithFormat:@"connect skipped already-active state=%@ our=%d reason=%@",
               AVStatusLabel(status), sConnectedByUs ? 1 : 0, reason]);
        AVFinish();
        return;
    }
    if (status == kAVStatusDisconnecting) {
        AVLog([NSString stringWithFormat:@"connect skipped disconnecting reason=%@", reason]);
        AVFinish();
        return;
    }
    SEL startSel = sel_registerName("startVPNTunnelAndReturnError:");
    if (![connection respondsToSelector:startSel]) {
        AVLog(@"connect failed missing startVPNTunnelAndReturnError:");
        AVFinish();
        return;
    }
    NSError *error = nil;
    BOOL ok = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(connection, startSel, &error);
    if (ok) {
        BOOL restoring = [reason isEqualToString:@"respring"];
        sConnectedByUs = restoring ? [name isEqualToString:sPriorOwnedVPN] : [reason isEqualToString:@"app-need"];
        if (restoring) AVResumeWatch();
        else if (sConnectedByUs) AVBindWatch(sActiveNeedApp, NO);
        else AVClearWatch();
        AVLog([NSString stringWithFormat:@"connect ownership our=%d reason=%@", sConnectedByUs ? 1 : 0, reason]);
    }
    AVLog([NSString stringWithFormat:@"connect name=%@ result=%d error=%ld(%@) reason=%@",
           name, ok ? 1 : 0, (long)error.code, error.localizedDescription ?: @"", reason]);
    if (ok) {
        /* manager2: 仅诊断，3 秒后仍未进入连接态时打一行状态；不重置加载、不重建、不循环重试。 */
        NSString *stallName = [name copy];
        id stallConn = connection;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool {
                long st = AVConnectionStatus(stallConn);
                if (!AVStatusActive(st) && st != kAVStatusDisconnecting &&
                    [stallName isEqualToString:AVSelectedVPN() ?: @""]) {
                    AVLog([NSString stringWithFormat:@"connect stall name=%@ state=%ld(%@) our=%d",
                           stallName, st, AVStatusLabel(st), sConnectedByUs ? 1 : 0]);
                    AVLogConnDiag(stallName, stallConn, 0);
                }
            }
        });
    } else {
        AVLog([NSString stringWithFormat:@"connect failed name=%@ error=%ld; no alternate profile will be tried",
               name, (long)error.code]);
        AVLogConnDiag(name, connection, (long)error.code);
    }
    AVFinish();
    BOOL didSessionRetry = NO;
    if (!ok && (long)error.code == 1 &&
        AVInitHeadlessSession(connection, name, YES).length) {
        didSessionRetry = YES;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AVObserveStatus();
    });
    if (didSessionRetry) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (![name isEqual:AVSelectedVPN()]) return;
            if ([reason isEqual:@"respring"] && !sWasConnectedBeforeRespring) return;
            AVConnect(reason, YES);
        });
    }
}

static void AVAttemptRespringRestore(void) {
    if (!sWasConnectedBeforeRespring || !AVEnabled() || !AVFlag(@"turnOnAfterRespring")) {
        AVEndRestore();
        return;
    }
    NSString *name = AVSelectedVPN();
    id connection = AVEnsureConnection();
    long status = AVConnectionStatus(connection);
    if (AVStatusActive(status)) {
        if ([name isEqual:sPriorOwnedVPN]) { sConnectedByUs = YES; AVResumeWatch(); }
        AVLog([NSString stringWithFormat:@"respring-restore already-active name=%@ state=%@", name, AVStatusLabel(status)]);
        AVEndRestore();
        AVRecordConnectionState(status);
        return;
    }
    if (sRespringRetryAttempt >= 8) {
        AVLog([NSString stringWithFormat:@"respring-restore stopped name=%@ attempts=%lu state=%@; normal automatic matching resumes",
               name, (unsigned long)sRespringRetryAttempt, AVStatusLabel(status)]);
        AVEndRestore();
        AVRecordConnectionState(status);
        return;
    }
    sRespringRetryAttempt++;
    AVLog([NSString stringWithFormat:@"respring-restore attempt=%lu name=%@ state=%@",
           (unsigned long)sRespringRetryAttempt, name, AVStatusLabel(status)]);
    AVConnect(@"respring", YES);
    // Check the final result too, but do not issue a ninth request.
    if (!sRespringRetryScheduled) {
        sRespringRetryScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            sRespringRetryScheduled = NO;
            if (sWasConnectedBeforeRespring) AVAttemptRespringRestore();
        });
    }
}

static void AVDisconnect(NSString *reason, BOOL force) {
    if (!AVTryBegin()) {
        AVLog([NSString stringWithFormat:@"disconnect skipped busy reason=%@", reason]);
        return;
    }
    id connection = AVEnsureConnection();
    if ([reason isEqual:@"app-deleted"] && (!sConnectedByUs || ![sBoundVPN isEqual:sConnectionName])) {
        AVFinish(); return;
    }
    if (!connection) {
        AVLog([NSString stringWithFormat:@"disconnect failed no-connection reason=%@", reason]);
        AVFinish();
        return;
    }
    long status = AVConnectionStatus(connection);
    if (status == kAVStatusDisconnecting) {
        AVLog([NSString stringWithFormat:@"disconnect skipped already-disconnecting reason=%@", reason]);
        AVFinish();
        return;
    }
    if (status != kAVStatusConnected && status != kAVStatusConnecting && status != kAVStatusReasserting) {
        AVLog([NSString stringWithFormat:@"disconnect skipped not-connected state=%@ reason=%@",
               AVStatusLabel(status), reason]);
        AVUpdateStatusPref();
        AVFinish();
        return;
    }
    if (!force && AVFlagDefault(@"protectManual", YES) && !sConnectedByUs) {
        AVLog([NSString stringWithFormat:@"disconnect skipped manual-connection-protected reason=%@", reason]);
        AVFinish();
        return;
    }
    SEL stopSel = sel_registerName("stopVPNTunnel");
    if (![connection respondsToSelector:stopSel]) {
        AVLog(@"disconnect failed missing stopVPNTunnel");
        AVFinish();
        return;
    }
    ((void (*)(id, SEL))objc_msgSend)(connection, stopSel);
    sConnectedByUs = NO;
    AVClearWatch();
    AVLog([NSString stringWithFormat:@"disconnect name=%@ result=sent reason=%@", AVSelectedVPN(), reason]);
    AVFinish();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AVObserveStatus();
    });
}

static BOOL AVMediaPlaying(void) {
    Class mediaClass = objc_getClass("SBMediaController");
    if (!mediaClass) return NO;
    id controller = AVSend(mediaClass, @"sharedInstance");
    if (!controller) return NO;
    if (AVBoolSend(controller, @"isPlaying")) return YES;
    return NO;
}

static NSArray *AVForegroundBundles(void) {
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    NSArray *apps = AVSend(controller, @"allApplications");
    NSMutableArray *foregrounds = [NSMutableArray array];
    if (![apps isKindOfClass:[NSArray class]]) return foregrounds;
    for (id app in apps) {
        NSString *bundle = AVSend(app, @"bundleIdentifier");
        if (![bundle isKindOfClass:[NSString class]] || !bundle.length) continue;
        id state = AVSend(app, @"processState");
        BOOL isForeground = AVBoolSend(state, @"isForeground");
        if (isForeground) [foregrounds addObject:bundle];
    }
    return foregrounds;
}

static int AVProcessState(NSString *bundle) {
    if (!bundle.length) return -1;
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = AVSend(controllerClass, @"sharedInstance");
    if (!controller) return -1;
    SEL sel = sel_registerName("applicationWithBundleIdentifier:");
    if (![controller respondsToSelector:sel]) return -1;
    id app = ((id (*)(id, SEL, id))objc_msgSend)(controller, sel, bundle);
    if (!app) return -1;
    id state = AVSend(app, @"processState");
    if (![state respondsToSelector:sel_registerName("isRunning")]) return -1;
    return AVBoolSend(state, @"isRunning");
}

static BOOL AVAppRunning(NSString *bundle) { return AVProcessState(bundle) > 0; }

// 1: card present, 0: absent from a readable snapshot, -1: inconclusive.
static int AVCardState(NSString *bundle) {
    @try {
        id controller = AVSend(objc_getClass("SBMainSwitcherViewController"), @"sharedInstance");
        id layouts = AVSend(controller, @"recentAppLayouts");
        if (!layouts) layouts = AVSend(AVSend(controller, @"switcherModel"), @"recentAppLayouts");
        if ([layouts isKindOfClass:[NSOrderedSet class]]) layouts = [layouts array];
        if (![layouts isKindOfClass:[NSArray class]]) return -1;
        BOOL uncertain = NO;
        for (id layout in layouts) {
            id items = AVSend(layout, @"allItems");
            if (!items) items = AVSend(layout, @"displayItems");
            if (!items) items = AVSend(layout, @"rolesToLayoutItemsMap");
            if ([items isKindOfClass:[NSOrderedSet class]]) items = [items array];
            if ([items isKindOfClass:[NSDictionary class]]) items = [items allValues];
            if ([items isKindOfClass:[NSSet class]]) items = [items allObjects];
            if (![items isKindOfClass:[NSArray class]] || ![items count]) { uncertain = YES; continue; }
            for (id item in items) {
                id display = AVSend(item, @"displayItem") ?: item;
                id ident = AVSend(display, @"bundleIdentifier") ?: AVSend(display, @"displayIdentifier");
                if ([bundle isEqual:ident]) return 1;
                if (![ident isKindOfClass:[NSString class]] || ![ident length]) uncertain = YES;
            }
        }
        return uncertain ? -1 : 0;
    } @catch (__unused NSException *exception) { return -1; }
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

static NSString *AVCachedSSID(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (sSSIDAt && (now - sSSIDAt) < 20.0) return sLastSSID;
    NSString *ssid = AVCurrentSSID();
    sLastSSID = [ssid copy];
    sSSIDAt = now;
    id stored = AVPref(@"currentSSID", nil);
    NSString *shown = ssid ?: @"(不可用)";
    if (![stored isKindOfClass:[NSString class]] || ![stored isEqualToString:shown])
        AVWritePref(@"currentSSID", shown);
    return ssid ?: @"";
}

static BOOL AVWiFiDisabled(void) {
    id configured = AVPref(@"disabledWiFiNetworks", @"");
    if (![configured isKindOfClass:[NSString class]] || ![(NSString *)configured length]) return NO;
    NSString *ssid = AVCachedSSID();
    if (!ssid.length) return NO;
    return AVListContains((NSString *)configured, ssid);
}

static NSString *AVOtherActiveVPNName(void) {
    if (!AVFlagDefault(@"avoidOtherVPN", YES)) return nil;
    if (!sVPNNames.count) return nil;
    NSString *selected = AVSelectedVPN();
    if (!sConnectionCache) sConnectionCache = [NSMutableDictionary dictionary];
    for (NSString *name in sVPNNames) {
        if (![name isKindOfClass:[NSString class]] || !name.length) continue;
        if ([name isEqualToString:selected]) continue;
        id connection = sConnectionCache[name];
        if (!connection) {
            connection = AVCreateConnection(name);
            if (connection) sConnectionCache[name] = connection;
        }
        if (!connection) continue;
        long status = AVConnectionStatus(connection);
        if (status == kAVStatusConnected || status == kAVStatusConnecting || status == kAVStatusReasserting)
            return name;
    }
    return nil;
}

static void AVRememberForeground(NSArray *foregrounds) {
    NSString *remember = nil;
    for (NSString *candidate in foregrounds) {
        if (![candidate isEqualToString:@"com.apple.Preferences"] &&
            ![candidate isEqualToString:@"com.apple.springboard"]) {
            remember = candidate;
            break;
        }
    }
    if (!remember || [remember isEqualToString:sLastRemembered ?: @""]) return;
    sLastRemembered = [remember copy];
    AVWritePref(@"lastForegroundApp", remember);
}

static void AVAutoEvaluateForeground(NSArray *reported) {
    AVRememberForeground(reported);
    NSMutableArray *foregrounds = [NSMutableArray arrayWithCapacity:reported.count];
    for (NSString *bundle in reported) {
        if ([bundle isEqualToString:@"com.apple.springboard"]) continue;
        [foregrounds addObject:bundle];
    }
    NSString *signature = foregrounds.count ? [foregrounds componentsJoinedByString:@"|"] : @"(home)";
    BOOL changed = ![signature isEqualToString:sLastSignature ?: @"<init>"];
    BOOL returnedFromApp = !foregrounds.count && sLastSignature.length && ![sLastSignature isEqualToString:@"(home)"];
    if (changed) sLastSignature = [signature copy];

    if (AVWiFiDisabled()) {
        if (changed) AVLog([NSString stringWithFormat:@"rule wifi-exception ssid=%@", sLastSSID ?: @""]);
        if (sConnectedByUs) AVDisconnect(@"wifi-exception", NO);
        AVClearWatch();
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
        if (sConnectedByUs && [sConnectionName isEqual:AVSelectedVPN()] && AVStatusActive(AVConnectionStatus(sConnection)) &&
            (!sBoundVPN || sRestoredWatch || ![sActiveNeedApp isEqual:needHit])) AVBindWatch(needHit, NO);
        if (![needHit isEqual:sActiveNeedApp]) AVResetPlayback();
        sActiveNeedApp = [needHit copy];
        if (sConnectedByUs && [sBoundVPN isEqual:sConnectionName] && AVFlag(@"holdWhenPlaying") && AVFlag(@"turnOffOnHome")) {
            AVBufferDecision(NO, NO, AVMediaPlaying(), [NSProcessInfo processInfo].systemUptime, 30);
        } else AVResetPlayback();
        sActiveGoneTicks = 0; sActiveGoneSince = 0;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        long status = AVConnectionStatus(sConnection);
        BOOL retry = !AVStatusActive(status) && (now - sLastConnectTry) > 30.0;
        if (changed || retry) {
            NSString *other = AVOtherActiveVPNName();
            if (other) {
                if (changed) AVLog([NSString stringWithFormat:@"auto app-need bundle=%@ skipped other-vpn=%@", needHit, other]);
                return;
            }
            if (changed) AVLog([NSString stringWithFormat:@"auto app-need bundle=%@", needHit]);
            /* 0.4.22: 前台切到需要 VPN 的 App 后短时进入 400ms 快档，压缩检测与握手确认延迟；
               连上或 2s 后自动回到常规省电频率。 */
            sFastUntil = now + 2.0;
            AVApplyTickSchedule();
            sLastConnectTry = now;
            AVConnect(@"app-need", YES);
        }
        return;
    }
    if (noNeedHit) {
        AVClearWatch();
        if (changed) {
            AVLog([NSString stringWithFormat:@"auto app-no-need bundle=%@", noNeedHit]);
            AVDisconnect(@"app-no-need", NO);
        }
        return;
    }

    if (!foregrounds.count) {
        BOOL activeAlive = sActiveNeedApp && AVAppRunning(sActiveNeedApp);
        BOOL playing = AVMediaPlaying();
        BOOL holding = AVFlag(@"holdWhenPlaying");
        BOOL homeRule = AVFlag(@"turnOffOnHome");
        if (holding && homeRule && sConnectedByUs && sActiveNeedApp && [sBoundVPN isEqual:sConnectionName] &&
            [sBoundVPN isEqual:AVSelectedVPN()] && AVStatusActive(AVConnectionStatus(sConnection))) {
            int limit = AVGraceSeconds([AVPref(@"bufferSeconds", @30) intValue]);
            BOOL waiting = sHeldHome && sSilentSince > 0;
            int action = AVBufferDecision(YES, returnedFromApp, playing, [NSProcessInfo processInfo].systemUptime, limit);
            if (action == 1) {
                if (!playing && !waiting) AVLog([NSString stringWithFormat:@"home buffer start limit=%d", limit]);
                if (playing && waiting) AVLog(@"home buffer resumed");
                return;
            }
            if (action == 2) {
                AVLog(@"home buffer expired");
                AVDisconnect(@"home-buffer-expired", NO);
                return;
            }
        } else AVResetPlayback();
        if (activeAlive && playing && holding) {
            if (changed) AVLog([NSString stringWithFormat:@"auto home hold-playing bundle=%@", sActiveNeedApp]);
            return;
        }
        if (homeRule) {
            if (changed && !returnedFromApp) AVLog(@"home skipped no-app-transition");
            if (returnedFromApp) {
                AVLog(@"auto home disconnect");
                AVDisconnect(@"home", NO);
                AVClearWatch();
            }
            return;
        }
        if (playing && AVFlag(@"holdWhenPlaying")) {
            if (changed) AVLog(@"auto home hold-playing");
            return;
        }
        if (activeAlive && changed) AVLog([NSString stringWithFormat:@"auto home background-keep bundle=%@", sActiveNeedApp]);
        return;
    }
    AVResetPlayback();
    /* Some unlisted app is in the foreground: keep the current state, but let
       AVCheckDeletedNeedApp decide whether the need-app was swiped away. */
}

static BOOL AVExitSample(int process, int card, BOOL restored, BOOL sawLive, BOOL sawCard) {
    // A verified present -> absent transition wins over a lingering player.
    if (card > 0) return NO;
    if (sawCard) return card == 0;
    // Without a baseline, absence alone cannot disconnect a live app.
    if (process > 0) return NO;
    if (restored && !sawLive) return card == 0 && process == 0;
    return process == 0;
}

static BOOL AVCardRemoved(BOOL seen, int card, BOOL foreground) {
    return seen && card == 0 && !foreground;
}

// Debounce only the weaker process-only fallback, never an observed card removal.
static BOOL AVExitReady(BOOL absent, NSTimeInterval now) {
    if (!absent) { sActiveGoneTicks = 0; sActiveGoneSince = 0; return NO; }
    if (sActiveGoneTicks++ == 0) sActiveGoneSince = now;
    return sActiveGoneTicks >= 2 && now - sActiveGoneSince >= 7.5;
}

static void AVCheckDeletedNeedApp(void) {
    if (!sBoundVPN || !sActiveNeedApp) return;
    if (!AVEnabled() || !AVFlag(@"turnOffWhenDeleted") || !sStartupStateDecided ||
        !AVWatchEligible(sConnectedByUs, [sBoundVPN isEqual:AVSelectedVPN()] && [sBoundVPN isEqual:sConnectionName],
                         AVListContains(AVPref(@"needVPNApps", @""), sActiveNeedApp)) ||
        !AVStatusActive(AVConnectionStatus(sConnection))) {
        AVExitReady(NO, 0); return;
    }
    int process = AVProcessState(sActiveNeedApp);
    int card = AVCardState(sActiveNeedApp);
    if (process > 0) sObservedLive = YES;
    if (card > 0) sObservedCard = YES;
    BOOL missing = AVExitSample(process, card, sRestoredWatch, sObservedLive, sObservedCard);
    BOOL foreground = [AVForegroundBundles() containsObject:sActiveNeedApp];
    if (foreground) missing = NO;
    int sample = (card + 1) * 100 + (process + 1) * 10 + (foreground ? 2 : 0) + (missing ? 1 : 0);
    if (sample != sLastExitSample) {
        sLastExitSample = sample;
        AVLog([NSString stringWithFormat:@"app-card bundle=%@ card=%d seen=%d process=%d fg=%d missing=%d", sActiveNeedApp, card, sObservedCard, process, foreground, missing]);
    }
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    if (AVCardRemoved(sObservedCard, card, foreground)) {
        AVLog([NSString stringWithFormat:@"auto app-gone immediate bundle=%@ process=%d restored=%d", sActiveNeedApp, process, sRestoredWatch]);
        AVDisconnect(@"app-deleted", NO);
        return;
    }
    if (!AVExitReady(missing, now)) return;
    AVLog([NSString stringWithFormat:@"auto app-gone bundle=%@ ticks=%d missing=%.1fs restored=%d card=%d", sActiveNeedApp, sActiveGoneTicks, now - sActiveGoneSince, sRestoredWatch, card]);
    AVDisconnect(@"app-deleted", NO);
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
    sAppsAt = [NSDate date].timeIntervalSince1970;
    AVWritePref(@"installedApps", list);
    AVLog([NSString stringWithFormat:@"app-list refreshed count=%lu", (unsigned long)list.count]);
}

static void AVSyncTarget(void);
// Observe VPN service IP publication, not preference selection or a generic utun.
// Resolve dynamically: some iOS builds do not export dynamic-store APIs.
typedef const void *AVStore;
static AVStore sServiceStore;
static CFPropertyListRef (*AVCopyService)(AVStore, CFStringRef);
static NSMutableSet *sLiveServices;
static BOOL AVServiceStarted(BOOL baseline, BOOL wasLive, BOOL live, BOOL enabled) {
    return !baseline && !wasLive && live && enabled;
}
static BOOL AVServiceHasAddress(NSString *key) {
    NSDictionary *state = CFBridgingRelease(AVCopyService(sServiceStore, (__bridge CFStringRef)key));
    if (![state isKindOfClass:[NSDictionary class]]) return NO;
    id addresses = state[@"Addresses"];
    return [addresses isKindOfClass:[NSArray class]] && [addresses count] > 0;
}
static void AVReadServiceChanges(NSArray *keys, BOOL baseline) {
    if (!sServiceStore || !sVPNNames.count) return;
    NSMutableSet *touched = [NSMutableSet set];
    for (NSString *key in keys) {
        NSArray *parts = [key componentsSeparatedByString:@"/"];
        if (parts.count == 5) [touched addObject:[parts[3] uppercaseString]];
    }
    NSString *candidate = nil;
    BOOL multiple = NO;
    for (NSString *name in sVPNNames) {
        NSString *uuid = [[sConfigIDsByName[name] description] uppercaseString];
        if (!uuid.length || (!baseline && ![touched containsObject:uuid])) continue;
        NSString *prefix = [@"State:/Network/Service/" stringByAppendingString:uuid];
        BOOL live = AVServiceHasAddress([prefix stringByAppendingString:@"/IPv4"]) ||
                    AVServiceHasAddress([prefix stringByAppendingString:@"/IPv6"]);
        BOOL previous = [sLiveServices containsObject:uuid];
        if (live) [sLiveServices addObject:uuid]; else [sLiveServices removeObject:uuid];
        if (!baseline && previous != live) AVLog([NSString stringWithFormat:@"vpn service edge name=%@ live=%d", name, live]);
        if (!AVServiceStarted(baseline, previous, live, sLastEnabled)) continue;
        if (candidate) multiple = YES;
        candidate = name;
    }
    if (candidate && !multiple && AVEnabled()) {
        AVFollowStart(candidate, @"service address");
        AVSyncTarget();
    }
}
static void AVServiceChanged(AVStore store, CFArrayRef keys, void *info) {
    (void)store; (void)info;
    @autoreleasepool { AVReadServiceChanges((__bridge NSArray *)keys, NO); }
}
static void AVInstallServiceObserver(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *lib = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY);
        if (!lib) return;
        AVStore (*create)(CFAllocatorRef, CFStringRef, void (*)(AVStore, CFArrayRef, void *), void *) = dlsym(lib, "SCDynamicStoreCreate");
        Boolean (*subscribe)(AVStore, CFArrayRef, CFArrayRef) = dlsym(lib, "SCDynamicStoreSetNotificationKeys");
        Boolean (*enqueue)(AVStore, dispatch_queue_t) = dlsym(lib, "SCDynamicStoreSetDispatchQueue");
        AVCopyService = dlsym(lib, "SCDynamicStoreCopyValue");
        if (!create || !subscribe || !enqueue || !AVCopyService) return;
        AVStore store = create(NULL, CFSTR("AutoVPNControl"), AVServiceChanged, NULL);
        if (!store) return;
        NSArray *patterns = @[@"State:/Network/Service/[^/]+/IPv[46]"];
        if (!subscribe(store, NULL, (__bridge CFArrayRef)patterns) || !enqueue(store, dispatch_get_main_queue())) {
            CFRelease(store); return;
        }
        sServiceStore = store;
        sLiveServices = [NSMutableSet set];
        AVReadServiceChanges(nil, YES);
    });
}

// One immediate and one trailing sample per burst. No new recurring timer.
static void AVNetworkHint(void) {
    static BOOL pending;
    if (!sLastEnabled || sLocked || !sVPNNames.count || pending) return;
    pending = YES;
    sLastManagerScanAt = 0;
    AVScanActiveVPNManagers();
    AVSyncTarget();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        pending = NO;
        if (!sLastEnabled || sLocked) return;
        sLastManagerScanAt = 0;
        AVScanActiveVPNManagers();
        AVSyncTarget();
    });
}

static void AVRefreshVPNList(void) {
    Class managerClass = objc_getClass("NEConfigurationManager");
    SEL loadSel = sel_registerName("loadConfigurationsWithCompletionQueue:handler:");
    id manager = AVSend(managerClass, @"sharedManager");
    if (!manager || ![manager respondsToSelector:loadSel]) {
        AVLog(@"vpn-list failed missing-manager");
        return;
    }
    ((void (*)(id, SEL, id, id))objc_msgSend)(manager, loadSel, dispatch_get_main_queue(), ^(NSArray *configs, NSError *error) {
        if (error) {
            AVLog([NSString stringWithFormat:@"vpn-list load-error code=%ld", (long)error.code]);
            return;
        }
        NSMutableArray *names = [NSMutableArray array];
        NSMutableArray *enabledNames = [NSMutableArray array];
        NSMutableArray *details = [NSMutableArray array];
        for (id config in configs) {
            id name = AVSend(config, @"name");
            if (![name isKindOfClass:[NSString class]] || ![(NSString *)name length]) continue;
            id ident = AVSend(config, @"identifier");
            if (ident) {
                if (!sConfigIDsByName) sConfigIDsByName = [NSMutableDictionary dictionary];
                sConfigIDsByName[name] = ident;
            }
            id vpn = AVSend(config, @"VPN");
            if (!vpn && [config respondsToSelector:sel_registerName("VPN")]) {
                if ([config respondsToSelector:sel_registerName("vpn")]) vpn = AVSend(config, @"vpn");
            }
            if (!vpn) continue;
            BOOL enabled = AVBoolSend(vpn, @"isEnabled");
            if (![names containsObject:name]) {
                [names addObject:name];
                [details addObject:[NSString stringWithFormat:@"%@:%d", name, enabled ? 1 : 0]];
            }
            if (enabled && ![enabledNames containsObject:name]) [enabledNames addObject:name];
        }
        [names sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        [enabledNames sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        sVPNNames = [names copy];
        if (names.count) AVInstallServiceObserver();
        sVPNNamesAt = [NSDate date].timeIntervalSince1970;
        if (sConnectionCache) {
            NSMutableDictionary *filtered = [NSMutableDictionary dictionary];
            for (NSString *name in names) {
                id cached = sConnectionCache[name];
                if (cached) filtered[name] = cached;
            }
            sConnectionCache = filtered;
        }
        AVWritePref(@"availableVPNs", names);
        AVLog([NSString stringWithFormat:@"vpn-list count=%lu enabled=%@",
               (unsigned long)names.count, [details componentsJoinedByString:@", "]]);
        static BOOL sConfigIDsLogged = NO;
        if (!sConfigIDsLogged) AVLog([NSString stringWithFormat:@"vpn service observer=%d", sServiceStore != NULL]);
        if (!sConfigIDsLogged) {
            sConfigIDsLogged = YES;
            NSMutableArray *idItems = [NSMutableArray array];
            for (NSString *k in sConfigIDsByName) {
                [idItems addObject:[NSString stringWithFormat:@"%@=%@", k, sConfigIDsByName[k]]];
            }
            AVLog([NSString stringWithFormat:@"vpn config ids=%@", [idItems componentsJoinedByString:@", "]]);
            AVLogLoadedManagers();
        }
        AVLog([NSString stringWithFormat:@"vpn-list count=%lu enabled=%@",
               (unsigned long)names.count, [details componentsJoinedByString:@", "]]);
    });
}

static void AVRefreshDerivedListsIfNeeded(BOOL force) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (force || (now - sAppsAt) > 300.0) AVRefreshAppList();
    if (force || (now - sVPNNamesAt) > 180.0) AVRefreshVPNList();
}

static void AVForceScanNow(void) {
    NSArray *foregrounds = AVForegroundBundles();
    AVCachedSSID();
    NSString *list = foregrounds.count ? [foregrounds componentsJoinedByString:@"|"] : @"(none)";
    long status = AVConnectionStatus(sConnection);
    AVLog([NSString stringWithFormat:@"manual-scan enabled=%d selected=%@ state=%@ our=%d activeNeed=%@ fg=%@ ssid=%@ media=%d vpns=%@",
           AVEnabled() ? 1 : 0, AVSelectedVPN(), AVStatusLabel(status), sConnectedByUs ? 1 : 0,
           sActiveNeedApp ?: @"(none)", list, sLastSSID ?: @"(unknown)", AVMediaPlaying() ? 1 : 0,
           sVPNNames ? [sVPNNames componentsJoinedByString:@","] : @"(unknown)"]);
}

static void AVWriteLogTailToPrefs(void) {
    NSArray *tail = sLogTail ? [sLogTail copy] : @[];
    AVWritePref(@"logTail", tail);
    AVLog([NSString stringWithFormat:@"log-tail dumped lines=%lu", (unsigned long)tail.count]);
}

/* 0.4.22 省电：自适应主轮询——启用且解锁 2s，锁屏 10s，总开关关闭 6s。
   系统 VPN 状态变化走 NEVPNStatusDidChangeNotification 事件驱动，降频不丢边沿。 */
static NSTimeInterval AVEcoInterval(BOOL enabled, BOOL locked, BOOL fast, BOOL active) {
    if (!enabled) return 60.0; // preference-only fallback if Darwin notification was missed
    if (locked) return 30.0;
    if (fast) return 0.4;
    return active ? 2.0 : 6.0;
}

static void AVApplyTickSchedule(void) {
    if (!sTimerKeepAlive) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    BOOL active = sBusy || sConnectedByUs || sBoundVPN || sRespringRecoveryLock ||
                  AVStatusActive(sLastObservedStatus) || sLastObservedStatus == 5;
    NSTimeInterval target = AVEcoInterval(sLastEnabled, sLocked, now < sFastUntil, active);
    if (target == sTickInterval) return;
    sTickInterval = target;
    dispatch_source_set_timer(sTimerKeepAlive,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(target * NSEC_PER_SEC)),
                              (uint64_t)(target * NSEC_PER_SEC),
                              200ull * NSEC_PER_MSEC);
}

static void AVLockStateChanged(int token) {
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
    BOOL wasLocked = sLocked;
    sLocked = (state != 0);
    if (sLocked) ++sFrontEpoch;
    if (sLocked && !wasLocked) {
        AVResetPlayback();
        AVLog(@"lock state=locked");
        if (AVEnabled() && AVFlag(@"turnOffWhenLocked")) {
            if (AVFlag(@"holdWhenPlaying") && AVMediaPlaying()) {
                AVLog(@"lock hold-playing");
            } else {
                AVLog(@"auto lock disconnect");
                AVDisconnect(@"lock", NO);
            }
        }
    } else if (!sLocked && wasLocked) {
        AVLog(@"lock state=unlocked");
        sFastUntil = [NSDate date].timeIntervalSince1970 + 2.0;
        sLastSignature = nil;
    }
    AVApplyTickSchedule();
}

static BOOL AVHasConfiguredRules(void) {
    id need = AVPref(@"needVPNApps", @"");
    id noNeed = AVPref(@"noNeedVPNApps", @"");
    id wifi = AVPref(@"disabledWiFiNetworks", @"");
    if ([need isKindOfClass:[NSString class]] && [(NSString *)need length]) return YES;
    if ([noNeed isKindOfClass:[NSString class]] && [(NSString *)noNeed length]) return YES;
    if ([wifi isKindOfClass:[NSString class]] && [(NSString *)wifi length]) return YES;
    if (AVFlag(@"turnOffOnHome")) return YES;
    if (AVFlag(@"turnOffWhenLocked")) return YES;
    if (AVFlag(@"turnOffWhenDeleted")) return YES;
    return NO;
}

static void AVSyncTarget(void) {
    NSString *selected = AVSelectedVPN();
    if (![selected isEqualToString:sLastSelected ?: @""]) {
        NSString *oldName = [sLastSelected copy];
        id oldConnection = sConnection;
        long oldStatus = AVConnectionStatus(oldConnection);
        if ([oldName isEqualToString:sConnectionName] && oldConnection && sConnectedByUs && AVStatusActive(oldStatus)) {
            SEL stopSel = sel_registerName("stopVPNTunnel");
            if ([oldConnection respondsToSelector:stopSel]) {
                ((void (*)(id, SEL))objc_msgSend)(oldConnection, stopSel);
                AVLog([NSString stringWithFormat:@"selected-vpn switch stopped old-owned name=%@", oldName ?: @""]);
            }
        }
        sConnectedByUs = NO;
        AVClearWatch();
        sPriorOwnedVPN = nil;
        sLastSelected = [selected copy];
        sLastSignature = nil;
        sLastConnectTry = 0;
        AVLog([NSString stringWithFormat:@"selected-vpn changed old=%@ new=%@", oldName ?: @"", selected]);
        AVEnsureConnection();
        AVUpdateStatusPref();
    }
}

static void AVTick(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (sBusy && (now - sBusyAt) > 12.0) {
        AVLog([NSString stringWithFormat:@"busy-timeout reset age=%.1fs", now - sBusyAt]);
        AVFinish();
    }

    BOOL enabled = AVEnabled();
    if (enabled != sLastEnabled) {
        AVResetPlayback();
        sLastEnabled = enabled;
        ++sFrontEpoch;
        sLastSignature = nil;
        sLastConnectTry = 0;
        AVLog(enabled ? @"rule-switch enabled=1" : @"rule-switch enabled=0");
        AVApplyTickSchedule();
    }

    if (!enabled) return;
    AVObserveStatus();
    AVApplyTickSchedule();

    /* 0.4.21: 已移除设置页手动选择分支；真相源只有系统连接/断开边沿写入的 lastConnectedVPN。 */
    AVScanActiveVPNManagers();

    AVSyncTarget();

    if (sLocked) { AVExitReady(NO, 0); return; }

    if ((now - sLastSSIDRefreshAt) >= 90.0) {
        sLastSSIDRefreshAt = now;
        AVCachedSSID();
    }

    AVRefreshDerivedListsIfNeeded(NO);
    if (!AVHasConfiguredRules()) return;

    AVAutoEvaluateForeground(AVForegroundBundles());
    AVCheckDeletedNeedApp();
}

static void AVStartAutomaticRules(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sTimerKeepAlive = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(sTimerKeepAlive, DISPATCH_TIME_NOW, 2000ull * NSEC_PER_MSEC, 200ull * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(sTimerKeepAlive, ^{
            @autoreleasepool {
                AVTick();
            }
        });
        dispatch_resume(sTimerKeepAlive);
        static int prefsToken;
        notify_register_dispatch("com.15set.autovpncontrol.rulechange", &prefsToken, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            CFPreferencesAppSynchronize((__bridge CFStringRef)kAVDomain);
            AVTick();
        });

        notify_register_dispatch("com.apple.springboard.lockstate", &sLockToken, dispatch_get_main_queue(), ^(int token) {
            AVLockStateChanged(token);
        });
        uint64_t initialState = 0;
        if (notify_get_state(sLockToken, &initialState) == NOTIFY_STATUS_OK) sLocked = (initialState != 0);
        // Preserve the first immediate tick when starting unlocked.
        if (sLocked || !sLastEnabled) AVApplyTickSchedule();
        AVLog([NSString stringWithFormat:@"automatic rules started interval=%.0fms build=%@", sTickInterval * 1000.0, kAVBuild]);
    });
}

static void AVRespring(void) {
    AVLog(@"respring requested");
    kill(getpid(), SIGKILL);
}

static BOOL AVSystemVPNActive(void) {
    Class cls = objc_getClass("SBTelephonyManager");
    id manager = cls ? AVSend(cls, @"sharedTelephonyManager") : nil;
    return AVBoolSend(manager, @"isUsingVPNConnection");
}

static void AVSystemVPNChanged(void) {
    BOOL active = AVSystemVPNActive();
    AVLog([NSString stringWithFormat:@"system-vpn changed active=%d selected=%@ recent=%@", active ? 1 : 0, AVSelectedVPN(), AVRecentConnectedVPN() ?: @"(none)"]);
    sLastManagerScanAt = 0;
    AVScanActiveVPNManagers();
    AVSyncTarget();
    AVUpdateStatusPref();
}

static void AVNotify(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    NSString *notification = (__bridge NSString *)name;
    if ([notification isEqualToString:@"SBVPNConnectionChangedNotification"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ AVSystemVPNChanged(); });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([notification isEqualToString:@"com.15set.autovpncontrol.connect"]) AVConnect(@"manual", NO);
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.disconnect"]) AVDisconnect(@"manual", YES);
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.scan"]) AVForceScanNow();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.refreshapps"]) AVRefreshAppList();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.refreshvpns"]) AVRefreshVPNList();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.dumplog"]) AVWriteLogTailToPrefs();
        else if ([notification isEqualToString:@"com.15set.autovpncontrol.respring"]) AVRespring();
    });
}

/* 0.4.22: 前台切换事件驱动加速——消除 2s 轮询带来的 1-2s 连接延迟。
   监听常见 SpringBoard 前台通知名（监听不存在的名字无副作用），命中且前台已是需要 VPN 的 App 时
   立刻启动 400ms 快档并评估连接；断开类规则仍走原轮询，避免切换瞬间误断。 */
// Coalesce process notifications; read the switcher after the current UI event.
static void AVScheduleCardCheck(void) {
    static BOOL queued = NO;
    if (queued || !sActiveNeedApp || !sBoundVPN || !sConnectedByUs || sLocked || !sLastEnabled) return;
    queued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        queued = NO;
        if (!sLocked && sBoundVPN && sConnectedByUs) AVCheckDeletedNeedApp();
    });
}

// Only a hint: never start from the notification payload, or infer a home transition here.
static BOOL AVFrontReady(BOOL enabled, BOOL locked, unsigned ticket, unsigned epoch) {
    return enabled && !locked && ticket == epoch;
}
static BOOL AVTargetVisible(NSString *need) {
    id controller = AVSend(objc_getClass("SBApplicationController"), @"sharedInstance");
    SEL sel = sel_registerName("applicationWithBundleIdentifier:");
    if (![controller respondsToSelector:sel]) return YES; // full snapshot fallback
    for (NSString *item in [need componentsSeparatedByString:@","]) {
        NSString *bid = [item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!bid.length) continue;
        id app = ((id (*)(id, SEL, id))objc_msgSend)(controller, sel, bid);
        if (AVBoolSend(AVSend(app, @"processState"), @"isForeground")) return YES;
    }
    return NO;
}

static BOOL sFrontPending = NO;
static unsigned sFrontTicket = 0;
static void AVProbeFront(unsigned ticket, NSString *source, double start, unsigned step) {
    if (ticket != sFrontTicket) return;
    sFrontPending = NO;
    if (!AVFrontReady(sLastEnabled, sLocked, ticket, sFrontEpoch) || !AVEnabled()) return;
    NSString *need = AVPref(@"needVPNApps", @"");
    if (![need isKindOfClass:[NSString class]] || !need.length) return;
    if (AVTargetVisible(need)) {
        NSArray *snapshot = AVForegroundBundles();
        for (NSString *bid in snapshot) {
            if (!AVListContains(need, bid)) continue;
            if (AVStatusActive(AVConnectionStatus(sConnection)) && [bid isEqualToString:sActiveNeedApp]) return;
            AVScanActiveVPNManagers();
            AVSyncTarget();
            AVLog([NSString stringWithFormat:@"fg confirmed source=%@ step=%u delay=%.0fms", source, step,
                   ([NSProcessInfo processInfo].systemUptime - start) * 1000.0]);
            AVAutoEvaluateForeground(snapshot);
            return;
        }
    }
    // Three bounded, targeted rechecks; no VPN scan for unrelated apps.
    static const unsigned gaps[] = {90, 170, 340};
    if (step >= sizeof(gaps)/sizeof(gaps[0])) return;
    sFrontPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)gaps[step] * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        AVProbeFront(ticket, source, start, step + 1);
    });
}

static void AVFrontHint(NSString *source) {
    if (sLocked || !sLastEnabled || (sFrontPending && sFrontTicket == sFrontEpoch)) return;
    sFrontPending = YES;
    unsigned ticket = sFrontTicket = ++sFrontEpoch;
    double start = [NSProcessInfo processInfo].systemUptime;
    dispatch_async(dispatch_get_main_queue(), ^{ AVProbeFront(ticket, source, start, 0); });
}

// Optional display transition observer, not a method replacement. Fall back on older systems.
static void AVObserveDisplay(void) {
    static id monitor;
    @try {
        Class cls = objc_getClass("FBSDisplayLayoutMonitor");
        id config = AVSend(objc_getClass("FBSDisplayLayoutMonitorConfiguration"), @"configurationForDefaultMainDisplayMonitor");
        SEL make = sel_registerName("monitorWithConfiguration:");
        SEL set = sel_registerName("setTransitionHandler:");
        if (!config || ![config respondsToSelector:set] || ![cls respondsToSelector:make]) return;
        void (^handler)(id, id) = ^(id sender, id transition) {
            (void)sender; (void)transition;
            dispatch_async(dispatch_get_main_queue(), ^{ AVFrontHint(@"display"); });
        };
        ((void (*)(id, SEL, id))objc_msgSend)(config, set, handler);
        monitor = ((id (*)(id, SEL, id))objc_msgSend)(cls, make, config);
        if (monitor) AVLog(@"fg display observer ready");
    } @catch (NSException *exception) { (void)exception; AVLog(@"fg display observer unavailable"); }
}

static void AVObserveForegroundEvents(void) {
    static int frontToken;
    notify_register_dispatch("com.apple.springboard.frontmostapplicationchanged", &frontToken, dispatch_get_main_queue(), ^(int token) {
        (void)token; AVFrontHint(@"frontmost");
    });
    dispatch_async(dispatch_get_main_queue(), ^{ AVObserveDisplay(); });
    NSArray *names = @[
        @"SBApplicationDidActivateNotification",
        @"SBApplicationDidDeactivateNotification",
        @"SBApplicationDidTerminateNotification",
        @"SBApplicationDidChangeProcessStateNotification",
        @"SBApplicationProcessStateDidChangeNotification",
        @"SBWorkspaceApplicationDidActivateNotification",
        @"SBWorkspaceApplicationDidDeactivateNotification",
        @"SBSceneDidBecomeActiveNotification",
        @"SBUIControllerDidActivateApplicationNotification"
    ];
    for (NSString *name in names) {
        [[NSNotificationCenter defaultCenter] addObserverForName:name
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            @autoreleasepool {
                AVScheduleCardCheck();
                if (![note.name isEqualToString:@"SBApplicationDidTerminateNotification"]) AVFrontHint(note.name);
            }
        }];
    }
}

__attribute__((constructor)) static void AutoVPNControlInit(void) {
    NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
    if (![bundle isEqualToString:@"com.apple.springboard"]) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray *names = @[@"connect", @"disconnect", @"scan", @"respring", @"refreshapps", @"refreshvpns", @"dumplog", @"SBVPNConnectionChangedNotification"];
    for (NSString *name in names) {
        NSString *full = [name isEqualToString:@"SBVPNConnectionChangedNotification"] ? name :
                         [@"com.15set.autovpncontrol." stringByAppendingString:name];
        CFNotificationCenterAddObserver(center, NULL, AVNotify, (__bridge CFStringRef)full, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    sLastEnabled = AVEnabled();
    sLastSelected = [AVSelectedVPN() copy];
    sWasConnectedBeforeRespring = [AVPref(@"lastVPNWasConnected", @NO) boolValue];
    if (sWasConnectedBeforeRespring) sPriorOwnedVPN = [AVPref(@"lastOwnedVPN", @"") copy];
    id remembered = AVPref(@"lastForegroundApp", @"");
    sLastRemembered = [remembered isKindOfClass:[NSString class]] ? [remembered copy] : @"";
    AVStartAutomaticRules();
    AVObserveForegroundEvents();
    static int netToken;
    notify_register_dispatch("com.apple.system.config.network_change", &netToken, dispatch_get_main_queue(), ^(int token) {
        (void)token; AVNetworkHint();
    });
    [[NSNotificationCenter defaultCenter] addObserverForName:@"NEVPNStatusDidChangeNotification"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        @autoreleasepool {
            id changed = note.object;
            long changedStatus = AVConnectionStatus(changed);
            NSString *changedName = nil;
            if (changed && changed == sConnection) changedName = sConnectionName;
            if (changed && !changedName.length) {
                for (NSString *key in sConnectionCache) {
                    if (sConnectionCache[key] == changed) { changedName = key; break; }
                }
            }
            if (!changedName.length) {
                id reported = AVSend(changed, @"configurationName");
                if ([reported isKindOfClass:[NSString class]]) changedName = reported;
            }
            AVLog([NSString stringWithFormat:@"status-notify name=%@ state=%ld(%@)",
                   changedName ?: @"(unknown)", changedStatus, AVStatusLabel(changedStatus)]);
            if (changedName.length) {
                if (!sScanStatusByName) sScanStatusByName = [NSMutableDictionary dictionary];
                NSNumber *last = sScanStatusByName[changedName];
                sScanStatusByName[changedName] = @(changedStatus);
                if (AVNewStart(last ? last.longValue : -1, changedStatus, YES))
                    AVFollowStart(changedName, @"status notification");
            } else {
                sLastManagerScanAt = 0;
                AVScanActiveVPNManagers();
            }
            AVSyncTarget();
            AVObserveStatus();
        }
    }];
    AVLog([NSString stringWithFormat:@"loaded springboard build=%@ enabled=%d selected=%@", kAVBuild, sLastEnabled ? 1 : 0, sLastSelected]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            AVEnsureConnection();
            AVUpdateStatusPref();
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            AVRefreshDerivedListsIfNeeded(YES);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            AVRefreshAppList();
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        @autoreleasepool {
            id connection = AVEnsureConnection();
            long status = AVConnectionStatus(connection);
            if (AVStatusActive(status)) {
                if (sWasConnectedBeforeRespring && sConnectionName.length && [sConnectionName isEqualToString:sPriorOwnedVPN]) {
                    sConnectedByUs = YES;
                    AVResumeWatch();
                }
                AVEndRestore();
                AVRecordConnectionState(status);
                AVLog([NSString stringWithFormat:@"respring-restore skipped already-active state=%@", AVStatusLabel(status)]);
                return;
            }
            if (!AVEnabled() || !AVFlag(@"turnOnAfterRespring") || !sWasConnectedBeforeRespring) {
                sStartupStateDecided = YES;
                AVRecordConnectionState(status);
                AVLog([NSString stringWithFormat:@"respring-restore skipped enabled=%d switch=%d wasConnected=%d",
                       AVEnabled() ? 1 : 0, AVFlag(@"turnOnAfterRespring") ? 1 : 0, sWasConnectedBeforeRespring ? 1 : 0]);
                return;
            }
            AVLog(@"auto respring connect (fixed VPN; retry while manager initializes)");
            sRespringTargetVPN = [AVSelectedVPN() copy];
            sRespringRecoveryLock = sRespringTargetVPN.length > 0;
            sRespringRetryAttempt = 0;
            AVLog([NSString stringWithFormat:@"respring-restore target locked name=%@", sRespringTargetVPN ?: @"(none)"]);
            AVAttemptRespringRestore();
        }
    });
}
