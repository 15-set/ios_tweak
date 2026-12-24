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
static NSString * const kAVBuild = @"0.4.16+managerfix1";
static NSTimeInterval const kAVFailCooldown = 180.0;
static NSUInteger const kAVMaxFailCache = 16;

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
static NSString *sLastManualSelected = nil;
static NSString *sLastSignature = nil;
static NSString *sActiveNeedApp = nil;
static int sActiveGoneTicks = 0;
static int sLockToken = 0;
static NSMutableArray *sLogTail = nil;
static NSString *sLastStatusText = nil;
static NSString *sLastRemembered = nil;
static NSMutableDictionary *sConnectionCache = nil;
static NSArray *sVPNNames = nil;
static NSArray *sEnabledVPNNames = nil;
static NSMutableDictionary *sFailedVPNs = nil;
static NSMutableDictionary *sConfigIDsByName = nil;
static NSMutableDictionary *sSessionRequestedAt = nil;
static NSMutableDictionary *sAltSessionTried = nil;
static BOOL sInFailoverRetry = NO;
static BOOL sLoadedManagersLogged = NO;
static NSTimeInterval sVPNNamesAt = 0;
static NSTimeInterval sAppsAt = 0;
static NSTimeInterval sLastConnectTry = 0;
static NSString *sLastSSID = nil;
static NSTimeInterval sSSIDAt = 0;
static dispatch_source_t sTimerKeepAlive = nil;
static BOOL sWasConnectedBeforeRespring = NO;
static BOOL sStartupStateDecided = NO;
static long sLastObservedStatus = -1;
static NSTimeInterval sLastManagerScanAt = 0;
static NSTimeInterval sLastManagerScanLogAt = 0;
static NSMutableDictionary *sManagerByName = nil;
static BOOL sManagerLoadAttempted = NO;
static BOOL sLoadAllAttempted = NO;
static NSTimeInterval sManagerLoadAt = 0;

static void AVLog(NSString *line) {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss";
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@", [fmt stringFromDate:[NSDate date]], line];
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
    if (AVFlagDefault(@"autoMatchRecentVPN", YES)) {
        NSString *recent = AVRecentConnectedVPN();
        if (recent.length) return recent;
    }
    id value = AVPref(@"selectedVPN", kAVDefaultVPN);
    return [value isKindOfClass:[NSString class]] && [value length] ? value : kAVDefaultVPN;
}

/* srcfix1: 只写 lastConnectedVPN，受 autoMatchRecentVPN 开关门控，且值变化才落盘。 */
static void AVWriteRecentVPN(NSString *name, NSString *reason) {
    if (![name isKindOfClass:[NSString class]] || !name.length) return;
    if (!AVFlagDefault(@"autoMatchRecentVPN", YES)) return;
    NSString *recent = AVRecentConnectedVPN();
    if ([name isEqualToString:recent ?: @""]) return;
    AVWritePref(@"lastConnectedVPN", name);
    AVLog([NSString stringWithFormat:@"auto-match recent-vpn=%@ (%@, previous=%@)",
           name, reason, recent ?: @"(none)"]);
}

/* srcfix1: 从内存日志尾倒序找最近一次真实连接成功的配置名。 */
static NSString *AVRecentSuccessFromLogTail(void) {
    NSArray *tail = sLogTail;
    for (NSInteger i = (NSInteger)tail.count - 1; i >= 0; i--) {
        NSString *line = tail[(NSUInteger)i];
        if (![line isKindOfClass:[NSString class]]) continue;
        NSRange r = [line rangeOfString:@"connect name="];
        if (r.location == NSNotFound) continue;
        NSString *rest = [line substringFromIndex:NSMaxRange(r)];
        NSRange r2 = [rest rangeOfString:@" result=1"];
        if (r2.location == NSNotFound) continue;
        NSString *candidate = [rest substringToIndex:r2.location];
        if (candidate.length) return candidate;
    }
    return nil;
}

/* srcfix2: 记录连接失败的配置，短时冷却，避免自动匹配反复撞已失效配置。 */
static void AVMarkVPNFailed(NSString *name, long errorCode) {
    if (!name.length) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (!sFailedVPNs) sFailedVPNs = [NSMutableDictionary dictionary];
    sFailedVPNs[name] = @(now);
    if (sFailedVPNs.count > kAVMaxFailCache) {
        NSMutableArray *oldest = [NSMutableArray array];
        for (NSString *key in sFailedVPNs) {
            NSTimeInterval at = [sFailedVPNs[key] doubleValue];
            if (now - at > kAVFailCooldown) [oldest addObject:key];
        }
        for (NSString *key in oldest) [sFailedVPNs removeObjectForKey:key];
        while (sFailedVPNs.count > kAVMaxFailCache) {
            NSString *oldestKey = nil;
            NSTimeInterval oldestAt = now;
            for (NSString *key in sFailedVPNs) {
                NSTimeInterval at = [sFailedVPNs[key] doubleValue];
                if (!oldestKey || at < oldestAt) { oldestKey = key; oldestAt = at; }
            }
            if (!oldestKey) break;
            [sFailedVPNs removeObjectForKey:oldestKey];
        }
    }
    AVLog([NSString stringWithFormat:@"auto-match failed name=%@ code=%ld cooling=%.0fs",
           name, errorCode, kAVFailCooldown]);
}

static BOOL AVIsVPNCooling(NSString *name) {
    if (!name.length || !sFailedVPNs) return NO;
    NSNumber *at = sFailedVPNs[name];
    if (!at) return NO;
    NSTimeInterval delta = [NSDate date].timeIntervalSince1970 - at.doubleValue;
    if (delta < kAVFailCooldown) return YES;
    [sFailedVPNs removeObjectForKey:name];
    return NO;
}

/* srcfix2: 在已启用配置里挑一个不在冷却期、且优先最近真实连上过的名字。 */
static NSString *AVPickUsableEnabledVPN(void) {
    NSArray *enabled = sEnabledVPNNames;
    if (!enabled.count) return nil;
    NSMutableArray *usable = [NSMutableArray array];
    for (NSString *name in enabled) {
        if (!AVIsVPNCooling(name)) [usable addObject:name];
    }
    if (!usable.count) return nil;
    /* manualfollow1: 用户在插件设置页手动选过的配置优先于作者默认首选。 */
    NSString *manual = AVPref(@"selectedVPN", @"");
    if ([manual isKindOfClass:[NSString class]] && [sVPNNames containsObject:manual] &&
        [usable containsObject:manual]) {
        return manual;
    }
    NSString *lastSuccess = AVPref(@"lastSuccessfulVPN", @"");
    if ([lastSuccess isKindOfClass:[NSString class]] && [usable containsObject:lastSuccess]) {
        return lastSuccess;
    }
    /* 作者默认首选即用户当前使用的闪连 LightXtreme VPN；升级首次无成功记录时直接命中，
       避免先撞一次更旧的已启用配置。 */
    if ([usable containsObject:kAVDefaultVPN]) return kAVDefaultVPN;
    NSString *fromLog = AVRecentSuccessFromLogTail();
    if (fromLog.length && [usable containsObject:fromLog]) return fromLog;
    return usable.firstObject;
}

/* srcfix1+srcfix2+manualfollow1: NEVPNConnection initHeadlessWithName: 在 SpringBoard 恒返回 Invalid(0)，
   改由 NEConfiguration 的 VPN.isEnabled 作为可用集；命中失败冷却时自动切换候选。
   manualfollow1: 只要 lastConnectedVPN 有效且不在冷却期，绝不覆盖——用户在系统设置里
   手动连过又断开的 VPN（如 VPN Rocket，其 isEnabled=0）必须保留为「最近连接」，
   否则每 8 秒的 fallback 会把它抹回 LightXtreme VPN / eVPN。
   返回 YES 表示 lastConnectedVPN 发生了变化。 */
static BOOL AVApplyEnabledVPNFallback(NSString *reason) {
    NSArray *enabled = sEnabledVPNNames;
    if (!enabled.count) return NO;
    NSString *recent = AVRecentConnectedVPN();
    if (recent.length && !AVIsVPNCooling(recent)) return NO;
    NSString *chosen = AVPickUsableEnabledVPN();
    if (!chosen.length) return NO;
    NSString *before = AVRecentConnectedVPN();
    AVWriteRecentVPN(chosen, reason);
    NSString *after = AVRecentConnectedVPN();
    return after.length && ![after isEqualToString:before ?: @""];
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
 * 或 updateSessionInfoForce:withCompletionHandler: 建立到 nehd 的会话，status 才会变成 Disconnected(1)，
 * 之后 startVPNTunnelAndReturnError: 才能从冷启动拉起隧道。 */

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
    id weakManager = AVSend(connection, @"weakmanager");
    AVLog([NSString stringWithFormat:@"vpn conn diag name=%@ err=%ld status=%ld initialized=%d installed=%d sessionType=%ld hasManager=%d hasWeak=%d hasSystemMgr=%d",
           name, errCode, AVConnectionStatus(connection),
           AVBoolProp(connection, @"initialized") ? 1 : 0,
           AVBoolProp(connection, @"installed") ? 1 : 0,
           AVLongProp(connection, @"sessionType"),
           manager ? 1 : 0,
           weakManager ? 1 : 0,
           (name.length && sManagerByName[name]) ? 1 : 0]);
}

/* managerfix1: +[NEVPNManager loadedManagers] 是以 NEConfiguration.identifier 为 key 的
   字典（不是 NSArray），旧版误判 non-array 而一直以为系统侧没有 manager。 */
static void AVCollectSystemManager(id mgr) {
    if (!mgr) return;
    id cfg = AVSend(mgr, @"configuration");
    NSString *name = AVSend(cfg, @"name");
    if (![name isKindOfClass:[NSString class]] || !name.length) return;
    if (!sManagerByName) sManagerByName = [NSMutableDictionary dictionary];
    if (sManagerByName.count >= 32 && !sManagerByName[name]) return;
    sManagerByName[name] = mgr;
}

static void AVLogLoadedManagers(void) {
    if (sLoadedManagersLogged) return;
    sLoadedManagersLogged = YES;
    Class managerClass = objc_getClass("NEVPNManager");
    SEL sel = sel_registerName("loadedManagers");
    if (!managerClass || ![managerClass respondsToSelector:sel]) {
        AVLog(@"loaded-managers unavailable");
        return;
    }
    id list = ((id (*)(id, SEL))objc_msgSend)(managerClass, sel);
    NSMutableArray *items = [NSMutableArray array];
    if ([list isKindOfClass:[NSDictionary class]]) {
        for (id key in (NSDictionary *)list) {
            id mgr = [(NSDictionary *)list objectForKey:key];
            AVCollectSystemManager(mgr);
            id cfg = AVSend(mgr, @"configuration");
            NSString *cname = AVSend(cfg, @"name");
            long status = AVConnectionStatus(AVSend(mgr, @"connection"));
            [items addObject:[NSString stringWithFormat:@"%@:%ld",
                              [cname isKindOfClass:[NSString class]] ? cname : @"(unnamed)", status]];
        }
        AVLog([NSString stringWithFormat:@"loaded-managers type=dict count=%lu cached=%lu detail=%@",
               (unsigned long)[(NSDictionary *)list count], (unsigned long)sManagerByName.count,
               [items componentsJoinedByString:@", "]]);
    } else if ([list isKindOfClass:[NSArray class]]) {
        for (id mgr in (NSArray *)list) {
            AVCollectSystemManager(mgr);
            id cfg = AVSend(mgr, @"configuration");
            NSString *cname = AVSend(cfg, @"name");
            long status = AVConnectionStatus(AVSend(mgr, @"connection"));
            [items addObject:[NSString stringWithFormat:@"%@:%ld",
                              [cname isKindOfClass:[NSString class]] ? cname : @"(unnamed)", status]];
        }
        AVLog([NSString stringWithFormat:@"loaded-managers type=array count=%lu cached=%lu detail=%@",
               (unsigned long)[(NSArray *)list count], (unsigned long)sManagerByName.count,
               [items componentsJoinedByString:@", "]]);
    } else {
        AVLog([NSString stringWithFormat:@"loaded-managers count=0 type=%@",
               list ? NSStringFromClass([list class]) : @"nil"]);
    }
}

/* managerfix1: 加载系统 NEVPNManager 表，拿到与 iOS 设置页同一类带 manager 绑定的
   NEVPNConnection（initWithGrade:connection:tunnelType: + setConfiguration:），
   取代无 manager 的 initHeadlessWithName: 裸连接。 */
static void AVLoadSystemManagers(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (sManagerLoadAttempted && (now - sManagerLoadAt) < 20.0) return;
    sManagerLoadAttempted = YES;
    sManagerLoadAt = now;
    if (!sManagerByName) sManagerByName = [NSMutableDictionary dictionary];
    Class managerClass = objc_getClass("NEVPNManager");
    if (!managerClass) return;

    SEL loadAllSel = sel_registerName("loadAllFromPreferencesWithCompletionHandler:");
    if (!sLoadAllAttempted && [managerClass respondsToSelector:loadAllSel]) {
        sLoadAllAttempted = YES;
        ((void (*)(id, SEL, id))objc_msgSend)(managerClass, loadAllSel, ^(id managers, NSError *error) {
            @autoreleasepool {
                if (error) {
                    AVLog([NSString stringWithFormat:@"vpn manager loadAll error=%ld", (long)error.code]);
                }
                if ([managers isKindOfClass:[NSArray class]]) {
                    for (id mgr in (NSArray *)managers) AVCollectSystemManager(mgr);
                } else if ([managers isKindOfClass:[NSDictionary class]]) {
                    for (id key in (NSDictionary *)managers) AVCollectSystemManager([(NSDictionary *)managers objectForKey:key]);
                }
                AVLogLoadedManagers();
                AVLog([NSString stringWithFormat:@"vpn manager loadAll done cached=%lu", (unsigned long)sManagerByName.count]);
            }
        });
        AVLog(@"vpn manager loadAll requested");
        return;
    }

    id shared = AVSend(managerClass, @"sharedManager");
    SEL loadSel = sel_registerName("loadFromPreferencesWithCompletionHandler:");
    if (!shared || ![shared respondsToSelector:loadSel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(shared, loadSel, ^(NSError *error) {
        @autoreleasepool {
            if (error) {
                AVLog([NSString stringWithFormat:@"vpn manager shared load error=%ld", (long)error.code]);
            }
            AVLogLoadedManagers();
            AVLog([NSString stringWithFormat:@"vpn manager shared load done cached=%lu", (unsigned long)sManagerByName.count]);
        }
    });
    AVLog(@"vpn manager shared load requested");
}

/* 返回实际调用的方法名，便于日志定位；NO 表示没有可用会话初始化方法。 */
static NSString *AVInitHeadlessSession(id connection, NSString *name, BOOL alternate) {
    if (!connection || !name.length) return nil;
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

    id ident = sConfigIDsByName[name];
    SEL createSel = sel_registerName("createSessionWithConfigurationIdentifier:forceInfoFetch:completionHandler:");
    SEL updateSel = sel_registerName("updateSessionInfoForce:withCompletionHandler:");
    SEL reloadSel = sel_registerName("reload");
    NSString *method = nil;

    BOOL useCreate = ident && [connection respondsToSelector:createSel];
    if (alternate) useCreate = !useCreate && ident && [connection respondsToSelector:createSel];

    if (!alternate && useCreate) {
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(connection, createSel, ident, YES, sessionCB);
        method = @"createSessionWithConfigurationIdentifier";
    } else if ((!alternate || !useCreate) && [connection respondsToSelector:updateSel]) {
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(connection, updateSel, YES, sessionCB);
        method = @"updateSessionInfoForce";
    } else if (!alternate && [connection respondsToSelector:reloadSel]) {
        ((void (*)(id, SEL))objc_msgSend)(connection, reloadSel);
        method = @"reload";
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
    AVLoadSystemManagers();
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

static void AVRecordConnectionState(long status) {
    if (!sStartupStateDecided) return;
    BOOL connected = AVStatusActive(status);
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

static void AVScanActiveVPNManagers(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    /* manualfollow1: 8s 内「开一下又关」的系统手动连接会被漏掉，缩短到 2.5s 只做轻量 status 读取。 */
    if ((now - sLastManagerScanAt) < 2.5) return;
    sLastManagerScanAt = now;
    if (!sVPNNames.count) return;
    if (!sConnectionCache) sConnectionCache = [NSMutableDictionary dictionary];
    NSMutableArray *details = [NSMutableArray array];
    NSString *best = nil;
    long bestRank = 0;
    for (NSString *name in sVPNNames) {
        id connection = [name isEqualToString:sConnectionName] ? sConnection : sConnectionCache[name];
        if (!connection) {
            connection = AVCreateConnection(name);
            if (connection) sConnectionCache[name] = connection;
        }
        long status = AVConnectionStatus(connection);
        [details addObject:[NSString stringWithFormat:@"%@:%ld", name, status]];
        long rank = status == kAVStatusConnected ? 3 : (status == kAVStatusReasserting ? 2 : (status == kAVStatusConnecting ? 1 : 0));
        if (rank > bestRank) { bestRank = rank; best = name; }
    }
    if ((now - sLastManagerScanLogAt) > 60.0 || best.length) {
        sLastManagerScanLogAt = now;
        AVLog([NSString stringWithFormat:@"recent-vpn scan configs=%lu selected=%@ recent=%@ detail=%@",
               (unsigned long)sVPNNames.count, AVSelectedVPN(), AVRecentConnectedVPN() ?: @"(none)",
               [details componentsJoinedByString:@", "]]);
    }
    if (best.length) {
        if (sFailedVPNs) [sFailedVPNs removeObjectForKey:best];
        AVWriteRecentVPN(best, @"headless NEVPNConnection status");
    } else {
        AVApplyEnabledVPNFallback(@"enabled config fallback");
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
    sConnection = AVCreateConnection(name);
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
    if (ok) sConnectedByUs = YES;
    AVLog([NSString stringWithFormat:@"connect name=%@ result=%d error=%ld(%@) reason=%@",
           name, ok ? 1 : 0, (long)error.code, error.localizedDescription ?: @"", reason]);
    if (ok) {
        AVWriteRecentVPN(name, @"connect success");
        AVWritePref(@"lastSuccessfulVPN", name);
        /* managerfix1: startVPNTunnelAndReturnError: 返回 YES 只代表请求已受理；
           若 3 秒后状态仍未进入连接/已连接，记为假成功并刷新系统 manager 表，
           让下一轮 30s 重试改用带 manager 绑定的系统连接。 */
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
                    sConnectedByUs = NO;
                    sManagerLoadAttempted = NO;
                    sManagerLoadAt = 0;
                    AVRefreshVPNList();
                }
            }
        });
    } else {
        AVMarkVPNFailed(name, (long)error.code);
        AVLogConnDiag(name, connection, (long)error.code);
    }
    AVFinish();
    BOOL didFailover = NO;
    BOOL didSessionRetry = NO;
    if (!ok) {
        AVRefreshVPNList();
        if (!sInFailoverRetry && (long)error.code == 1 &&
            AVInitHeadlessSession(connection, name, YES).length) {
            didSessionRetry = YES;
        } else if (!sInFailoverRetry) {
            didFailover = AVApplyEnabledVPNFallback(@"connect failed failover");
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AVObserveStatus();
    });
    if (didSessionRetry) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            sInFailoverRetry = YES;
            AVConnect(reason, YES);
            sInFailoverRetry = NO;
        });
    } else if (didFailover) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            sInFailoverRetry = YES;
            AVConnect(reason, YES);
            sInFailoverRetry = NO;
        });
    }
}

static void AVDisconnect(NSString *reason, BOOL force) {
    if (!AVTryBegin()) {
        AVLog([NSString stringWithFormat:@"disconnect skipped busy reason=%@", reason]);
        return;
    }
    id connection = AVEnsureConnection();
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

static void AVAutoEvaluateForeground(void) {
    NSArray *reported = AVForegroundBundles();
    AVRememberForeground(reported);
    NSMutableArray *foregrounds = [NSMutableArray arrayWithCapacity:reported.count];
    for (NSString *bundle in reported) {
        if ([bundle isEqualToString:@"com.apple.springboard"]) continue;
        [foregrounds addObject:bundle];
    }
    NSString *signature = foregrounds.count ? [foregrounds componentsJoinedByString:@"|"] : @"(home)";
    BOOL changed = ![signature isEqualToString:sLastSignature ?: @"<init>"];
    if (changed) sLastSignature = [signature copy];

    if (AVWiFiDisabled()) {
        if (changed) AVLog([NSString stringWithFormat:@"rule wifi-exception ssid=%@", sLastSSID ?: @""]);
        if (sConnectedByUs) AVDisconnect(@"wifi-exception", NO);
        sActiveNeedApp = nil;
        sActiveGoneTicks = 0;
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
        sActiveGoneTicks = 0;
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
            sLastConnectTry = now;
            AVConnect(@"app-need", YES);
        }
        return;
    }
    if (noNeedHit) {
        sActiveNeedApp = nil;
        sActiveGoneTicks = 0;
        if (changed) {
            AVLog([NSString stringWithFormat:@"auto app-no-need bundle=%@", noNeedHit]);
            AVDisconnect(@"app-no-need", NO);
        }
        return;
    }

    if (!foregrounds.count) {
        BOOL activeAlive = sActiveNeedApp && AVAppRunning(sActiveNeedApp);
        BOOL playing = AVMediaPlaying();
        if (activeAlive && playing && AVFlag(@"holdWhenPlaying")) {
            if (changed) AVLog([NSString stringWithFormat:@"auto home hold-playing bundle=%@", sActiveNeedApp]);
            return;
        }
        if (AVFlag(@"turnOffOnHome")) {
            if (changed) {
                AVLog(@"auto home disconnect");
                AVDisconnect(@"home", NO);
                sActiveNeedApp = nil;
                sActiveGoneTicks = 0;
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
    /* Some unlisted app is in the foreground: keep the current state, but let
       AVCheckDeletedNeedApp decide whether the need-app was swiped away. */
}

static void AVCheckDeletedNeedApp(void) {
    if (!AVEnabled() || !sActiveNeedApp) return;
    if (AVAppRunning(sActiveNeedApp)) {
        sActiveGoneTicks = 0;
        return;
    }
    sActiveGoneTicks++;
    if (sActiveGoneTicks < 2) return;
    if (AVAppRunning(sActiveNeedApp)) {
        sActiveGoneTicks = 0;
        return;
    }
    NSString *bundle = [sActiveNeedApp copy];
    AVLog([NSString stringWithFormat:@"auto app-gone bundle=%@ ticks=%d", bundle, sActiveGoneTicks]);
    if (AVFlag(@"turnOffWhenDeleted")) AVDisconnect(@"app-deleted", NO);
    sActiveNeedApp = nil;
    sActiveGoneTicks = 0;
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
        sEnabledVPNNames = [enabledNames copy];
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
        if (!sConfigIDsLogged) {
            sConfigIDsLogged = YES;
            NSMutableArray *idItems = [NSMutableArray array];
            for (NSString *k in sConfigIDsByName) {
                [idItems addObject:[NSString stringWithFormat:@"%@=%@", k, sConfigIDsByName[k]]];
            }
            AVLog([NSString stringWithFormat:@"vpn config ids=%@", [idItems componentsJoinedByString:@", "]]);
            AVLogLoadedManagers();
        }
        AVApplyEnabledVPNFallback(@"vpn-list enabled");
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

static void AVLockStateChanged(int token) {
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) return;
    BOOL wasLocked = sLocked;
    sLocked = (state != 0);
    if (sLocked && !wasLocked) {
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
        sLastSignature = nil;
    }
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

static void AVTick(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (sBusy && (now - sBusyAt) > 12.0) {
        AVLog([NSString stringWithFormat:@"busy-timeout reset age=%.1fs", now - sBusyAt]);
        AVFinish();
    }

    AVObserveStatus();

    /* manualfollow1: 用户在设置页手动选定某个 VPN 时同步为最近连接，清除其冷却，
       使手动选择在「自动匹配最近连接」开启时也不会被旧 recent 覆盖。 */
    NSString *manualPref = AVPref(@"selectedVPN", nil);
    if ([manualPref isKindOfClass:[NSString class]] && manualPref.length &&
        ![manualPref isEqualToString:sLastManualSelected ?: @""]) {
        sLastManualSelected = [manualPref copy];
        if (sFailedVPNs) [sFailedVPNs removeObjectForKey:manualPref];
        AVWritePref(@"lastConnectedVPN", manualPref);
        AVLog([NSString stringWithFormat:@"auto-match recent-vpn=%@ (manual preference)", manualPref]);
    }

    AVScanActiveVPNManagers();

    BOOL enabled = AVEnabled();
    if (enabled != sLastEnabled) {
        sLastEnabled = enabled;
        sLastSignature = nil;
        sLastConnectTry = 0;
        AVLog(enabled ? @"rule-switch enabled=1" : @"rule-switch enabled=0");
    }

    NSString *selected = AVSelectedVPN();
    if (![selected isEqualToString:sLastSelected ?: @""]) {
        NSString *oldName = [sLastSelected copy];
        id oldConnection = sConnection;
        long oldStatus = AVConnectionStatus(oldConnection);
        if (oldConnection && sConnectedByUs && AVStatusActive(oldStatus)) {
            SEL stopSel = sel_registerName("stopVPNTunnel");
            if ([oldConnection respondsToSelector:stopSel]) {
                ((void (*)(id, SEL))objc_msgSend)(oldConnection, stopSel);
                AVLog([NSString stringWithFormat:@"selected-vpn switch stopped old-owned name=%@", oldName ?: @""]);
            }
        }
        sConnectedByUs = NO;
        sLastSelected = [selected copy];
        sLastSignature = nil;
        sLastConnectTry = 0;
        AVLog([NSString stringWithFormat:@"selected-vpn changed old=%@ new=%@", oldName ?: @"", selected]);
        AVEnsureConnection();
        AVUpdateStatusPref();
    }

    if (sLocked) return;

    static int sTickCount = 0;
    sTickCount++;
    if ((sTickCount % 30) == 0) AVCachedSSID();

    AVRefreshDerivedListsIfNeeded(NO);
    if (!enabled) return;
    if (!AVHasConfiguredRules()) return;

    AVAutoEvaluateForeground();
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

        notify_register_dispatch("com.apple.springboard.lockstate", &sLockToken, dispatch_get_main_queue(), ^(int token) {
            AVLockStateChanged(token);
        });
        uint64_t initialState = 0;
        if (notify_get_state(sLockToken, &initialState) == NOTIFY_STATUS_OK) sLocked = (initialState != 0);
        AVLog([NSString stringWithFormat:@"automatic rules started interval=2000ms build=%@", kAVBuild]);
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
    if (active) AVUpdateStatusPref();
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

__attribute__((constructor)) static void AutoVPNControlInit(void) {
    NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
    if (![bundle isEqualToString:@"com.apple.springboard"]) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray *names = @[@"connect", @"disconnect", @"scan", @"respring", @"refreshapps", @"refreshvpns", @"dumplog", @"SBVPNConnectionChangedNotification"];
    for (NSString *name in names) {
        NSString *full = [@"com.15set.autovpncontrol." stringByAppendingString:name];
        CFNotificationCenterAddObserver(center, NULL, AVNotify, (__bridge CFStringRef)full, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    sLastEnabled = AVEnabled();
    sLastSelected = [AVSelectedVPN() copy];
    id initialManual = AVPref(@"selectedVPN", @"");
    sLastManualSelected = [initialManual isKindOfClass:[NSString class]] ? [initialManual copy] : @"";
    sWasConnectedBeforeRespring = [AVPref(@"lastVPNWasConnected", @NO) boolValue];
    id remembered = AVPref(@"lastForegroundApp", @"");
    sLastRemembered = [remembered isKindOfClass:[NSString class]] ? [remembered copy] : @"";
    AVStartAutomaticRules();
    AVLoadSystemManagers();
    [[NSNotificationCenter defaultCenter] addObserverForName:@"NEVPNStatusDidChangeNotification"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        @autoreleasepool {
            id changed = note.object;
            long changedStatus = AVConnectionStatus(changed);
            NSString *changedName = AVSend(changed, @"configurationName");
            if (![changedName isKindOfClass:[NSString class]] || ![(NSString *)changedName length]) {
                if (changed == sConnection) changedName = AVSelectedVPN();
            }
            AVLog([NSString stringWithFormat:@"status-notify name=%@ state=%ld(%@)",
                   changedName ?: @"(unknown)", changedStatus, AVStatusLabel(changedStatus)]);
            if ([changedName isKindOfClass:[NSString class]] && changedName.length && AVStatusActive(changedStatus)) {
                if (![changedName isEqualToString:AVRecentConnectedVPN() ?: @""]) {
                    AVWritePref(@"lastConnectedVPN", changedName);
                    AVLog([NSString stringWithFormat:@"auto-match recent-vpn=%@ (from notify)", changedName]);
                }
            }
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
            sStartupStateDecided = YES;
            id connection = AVEnsureConnection();
            long status = AVConnectionStatus(connection);
            BOOL active = AVStatusActive(status);
            if (active) {
                AVRecordConnectionState(status);
                AVLog([NSString stringWithFormat:@"respring-restore skipped already-active state=%@", AVStatusLabel(status)]);
                return;
            }
            if (!AVEnabled() || !AVFlag(@"turnOnAfterRespring") || !sWasConnectedBeforeRespring) {
                AVRecordConnectionState(status);
                AVLog([NSString stringWithFormat:@"respring-restore skipped enabled=%d switch=%d wasConnected=%d",
                       AVEnabled() ? 1 : 0, AVFlag(@"turnOnAfterRespring") ? 1 : 0, sWasConnectedBeforeRespring ? 1 : 0]);
                return;
            }
            AVLog(@"auto respring connect (vpn was connected before respring)");
            AVConnect(@"respring", YES);
        }
    });
}
