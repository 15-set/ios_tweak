#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>
#import <signal.h>
#import <errno.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <notify.h>
#import <time.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

static NSString *const PrefPath=@"/var/mobile/Library/Preferences/com.king.killyourapps.plist";
static NSString *const LogPath=@"/var/mobile/Documents/KillYourApps_log.txt";
static NSString *const kFrontHome=@"@home";

static NSMutableDictionary *deadlines;   // bid -> expiry (seconds since boot, double)
static NSMutableDictionary *lastTerm;    // bid -> pid (NSNumber) awaiting confirmation
static dispatch_source_t pollTimer;
static BOOL enabled=NO;
static NSDictionary *prefs;
static unsigned long pollTick=0;
static unsigned long diagTick=0;

// ---- memory-aware cleanup (beta26) ----
static NSMutableArray *recentOrder;      // recent foreground bundles, newest first
static NSMutableDictionary *deferLog;    // bid -> last "deferred" log time
static NSSet *memkeeperSet;              // MemKeeper protectApps
static BOOL memkeeperEnabled=NO, memkeeperAllApps=NO;
static BOOL memoryGate=YES;              // only kill when memory has pressure
static int memGateMB=250;                // kill when free+purgeable MB <= this
static BOOL skipNowPlaying=YES;
static BOOL respectMemKeeper=YES;
static int keepRecent=2;                 // keep the N most recently used apps
static BOOL emergencyClean=YES;          // under heavy pressure, ignore deadlines
static int emergencyVmLevel=2;           // vm_pressure_level >= this -> emergency
static int emergencyMB=150;              // free+purgeable MB <= this -> emergency
static BOOL emergencyAllApps=NO;         // emergency ignores whitelist (opt-in; default off)
static int lockToken=0;                  // com.apple.springboard.lockstate
static BOOL nightGuard=NO;               // night charging guard
static int nightStart=23, nightEnd=7;    // hours (0-23), window may cross midnight
static double nightTimeoutMin=1;         // timeout for all eligible apps at night
static BOOL sNightActive=NO;             // computed each poll
static NSMutableDictionary *bgSince;     // bid -> when first seen in background (boot seconds)
static long long kyaPageSize=16384;

static double bootTime(void) {
    static mach_timebase_info_data_t t;
    if (!t.denom) mach_timebase_info(&t);
    return (double)mach_continuous_time()*t.numer/t.denom/1e9;
}

// ---- XNU memory status (iOS 15: xnu-8020) ----
// kern.memorystatus_level            = available pages * 100 / total pages (0..100)
// kern.memorystatus_vm_pressure_level = vm_pressure_level_t (0 normal, 1 warning, 2 urgent, 3 critical)
static int SysctlInt(const char *name, int fallback) {
    int v=0; size_t sz=sizeof(v);
    if (sysctlbyname(name,&v,&sz,NULL,0)!=0) return fallback;
    return v;
}
static long long SysctlLL(const char *name) {
    long long v=0; size_t sz=sizeof(v);
    if (sysctlbyname(name,&v,&sz,NULL,0)!=0) return -1;
    return v;
}
typedef struct { int levelPct; int vmLevel; long long freeMB; } KYAMemState;
static KYAMemState ReadMemState(void) {
    KYAMemState m;
    m.levelPct=SysctlInt("kern.memorystatus_level",-1);
    m.vmLevel=SysctlInt("kern.memorystatus_vm_pressure_level",0);
    long long fp=SysctlLL("vm.page_free_count");
    long long pp=SysctlLL("vm.page_purgeable_count");
    if (fp<0) fp=0;
    if (pp<0) pp=0;
    m.freeMB=(fp+pp)*kyaPageSize/1048576;
    return m;
}
// 内存是否有压力：系统压力等级 >= urgent(2)，或 空闲+可回收 内存 <= 阈值。
// 真机日志显示 level% 滞后：free 只剩 44MB 时 level 仍报 38%；所以门控用 freeMB。
// vm_pressure_level 在内存充足时也会长期停在 1(warning)，故只把 >=2 当压力。
static BOOL MemPressure(const KYAMemState *m) {
    if (sNightActive) return YES;   // 夜间充电保护：不看内存，到期就清
    if (!memoryGate) return YES;
    if (m->vmLevel>=2) return YES;
    if (m->freeMB<=memGateMB) return YES;
    return NO;
}
static BOOL IsLocked(void) {
    if (!lockToken) return NO;
    uint64_t state=0;
    if (notify_get_state(lockToken,&state)!=NOTIFY_STATUS_OK) return NO;
    return state!=0;
}
static BOOL WhiteMode(void) {
    // 默认白名单（只清理勾选的 App，名单为空=什么都不清理）
    id w=prefs[@"WhitelistMode"];
    if (w==nil) return YES;
    return [w respondsToSelector:@selector(boolValue)] ? [w boolValue] : YES;
}
static BOOL IsCharging(void) {
    BOOL charging=NO;
    CFTypeRef info=IOPSCopyPowerSourcesInfo();
    if (!info) return NO;
    CFArrayRef list=IOPSCopyPowerSourcesList(info);
    if (list) {
        CFIndex n=CFArrayGetCount(list);
        for (CFIndex i=0;i<n && !charging;i++) {
            CFTypeRef ps=CFArrayGetValueAtIndex(list,i);
            CFDictionaryRef desc=IOPSGetPowerSourceDescription(info,ps);
            if (!desc) continue;
            CFStringRef st=(CFStringRef)CFDictionaryGetValue(desc,kIOPSPowerSourceStateKey);
            if (st && CFEqual(st,kIOPSACPowerValue)) charging=YES;
        }
        CFRelease(list);
    }
    CFRelease(info);
    return charging;
}
static BOOL InNightWindow(void) {
    if (nightStart==nightEnd) return NO;
    time_t now=time(NULL);
    struct tm tmv;
    if (!localtime_r(&now,&tmv)) return NO;
    int h=tmv.tm_hour;
    if (nightStart<nightEnd) return h>=nightStart && h<nightEnd;
    return h>=nightStart || h<nightEnd;
}
static void BumpRecent(NSString *front) {
    if (![front isKindOfClass:NSString.class] || !front.length || [front isEqualToString:kFrontHome]) return;
    if (!recentOrder) recentOrder=[NSMutableArray array];
    [recentOrder removeObject:front];
    [recentOrder insertObject:front atIndex:0];
    while (recentOrder.count>16) [recentOrder removeLastObject];
}
static NSSet *RecentKeepSet(void) {
    if (keepRecent<=0) return nil;
    if (!recentOrder.count) return nil;
    NSMutableSet *s=[NSMutableSet set];
    for (NSString *bid in recentOrder) {
        if ((int)s.count>=keepRecent) break;
        [s addObject:bid];
    }
    return s.count ? s : nil;
}

static void KYALog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);
static void KYALog(NSString *fmt, ...) {
    @try {
        va_list args; va_start(args, fmt);
        NSString *msg=[[NSString alloc] initWithFormat:fmt arguments:args];
        va_end(args);
        static NSDateFormatter *df=nil;
        if (!df) { df=[NSDateFormatter new]; df.dateFormat=@"HH:mm:ss"; }
        NSString *line=[NSString stringWithFormat:@"[%@] %@\n",[df stringFromDate:NSDate.date],msg];
        NSFileManager *fm=[NSFileManager defaultManager];
        if (![fm fileExistsAtPath:LogPath]) {
            [line writeToFile:LogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        NSFileHandle *h=[NSFileHandle fileHandleForWritingAtPath:LogPath];
        if (!h) return;
        [h seekToEndOfFile];
        [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        if ([h offsetInFile] > 400000) {
            [h closeFile];
            NSString *all=[NSString stringWithContentsOfFile:LogPath encoding:NSUTF8StringEncoding error:nil];
            NSArray *ls=[all componentsSeparatedByString:@"\n"];
            NSUInteger st=ls.count>200?ls.count-200:0;
            NSString *tail=[[ls subarrayWithRange:NSMakeRange(st,ls.count-st)] componentsJoinedByString:@"\n"];
            [tail writeToFile:LogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        [h closeFile];
    } @catch (__unused NSException *e) {}
}

static id Obj(id o, NSString *s) {
    SEL sel=NSSelectorFromString(s);
    if (!o || ![o respondsToSelector:sel]) return nil;
    NSMethodSignature *sig=[o methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments!=2 || sig.methodReturnType[0]!='@') return nil;
    return ((id(*)(id,SEL))objc_msgSend)(o,sel);
}
static BOOL Bool(id o,NSString *s,BOOL *valid) {
    SEL sel=NSSelectorFromString(s); if (valid) *valid=NO;
    if (!o || ![o respondsToSelector:sel]) return NO;
    NSMethodSignature *sig=[o methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments!=2 || !strchr("Bc",sig.methodReturnType[0])) return NO;
    if (valid) *valid=YES;
    return ((BOOL(*)(id,SEL))objc_msgSend)(o,sel);
}

static long long IntVal(id o,NSString *s,BOOL *valid) {
    SEL sel=NSSelectorFromString(s); if (valid) *valid=NO;
    if (!o || ![o respondsToSelector:sel]) return 0;
    NSMethodSignature *sig=[o methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments!=2) return 0;
    char rt=sig.methodReturnType[0];
    if (rt=='i'||rt=='I'||rt=='s') {
        if (valid) *valid=YES;
        return ((int(*)(id,SEL))objc_msgSend)(o,sel);
    }
    if (rt=='l'||rt=='L'||rt=='q'||rt=='Q') {
        if (valid) *valid=YES;
        return ((long long(*)(id,SEL))objc_msgSend)(o,sel);
    }
    return 0;
}

static NSString *NowPlayingBundle(void) {
    @try {
        id mc=Obj(NSClassFromString(@"SBMediaController"),@"sharedInstance");
        if (!mc) return nil;
        BOOL v=NO;
        BOOL playing=Bool(mc,@"isPlaying",&v);
        if (!v || !playing) return nil;
        id app=Obj(mc,@"nowPlayingApplication");
        id bid=Obj(app,@"bundleIdentifier");
        if ([bid isKindOfClass:NSString.class] && [bid length]) return bid;
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL ProcessAlive(long long pid) {
    if (pid<=0) return NO;
    if (kill((pid_t)pid,0)==0) return YES;
    return errno==EPERM;
}

static BOOL Protected(NSString *bid) {
    if (![bid isKindOfClass:NSString.class] || !bid.length) return YES;
    if ([bid hasPrefix:@"com.apple."] || [bid hasPrefix:@"system"] ||
        [bid hasPrefix:@"com.opa334."] || [bid hasPrefix:@"com.roothide."] ||
        [bid isEqualToString:@"com.king.killyourapps"] ||
        [bid isEqualToString:@"com.15set.memkeeper"]) return YES;
    // MemKeeper 里勾了“后台保活”的 App 一律不清理（避免两个插件互相打架）
    if (respectMemKeeper && memkeeperEnabled &&
        (memkeeperAllApps || (memkeeperSet && [memkeeperSet containsObject:bid]))) return YES;
    return NO;
}
static BOOL Allowed(NSString *bid) {
    if (!enabled || Protected(bid)) return NO;
    BOOL white=WhiteMode();
    NSString *listKey=white?@"WhitelistApps":@"BlacklistApps";
    id list=prefs[listKey]; BOOL selected=[list isKindOfClass:NSArray.class] && [list containsObject:bid];
    return white?selected:!selected;
}
// 默认后台超时：5 分钟（用户仍可在每个 App 下自行改成 1 分钟 ~ 10080 分钟）
// 紧急清理候选：黑名单中勾选的 App 永不紧急清；白名单模式默认紧急时忽略白名单，
// 这样白名单为空（不做定期清理）时，仍然保留内存压力兜底。
static BOOL EmergencyAllowed(NSString *bid) {
    if (!enabled || Protected(bid)) return NO;
    // 黑名单里的 App 视为“永远不清理”的全局保护名单：任何模式、紧急清理都不动它
    id bl=prefs[@"BlacklistApps"];
    if ([bl isKindOfClass:NSArray.class] && [bl containsObject:bid]) return NO;
    BOOL white=WhiteMode();
    if (white && emergencyAllApps) return YES;
    return Allowed(bid);
}
static double KYADuration(NSString *bid) {
    if (sNightActive) return nightTimeoutMin*60;   // 夜间充电保护：所有 App 用夜间超时
    id map=prefs[@"Timeouts"], v=[map isKindOfClass:NSDictionary.class]?map[bid]:nil;
    double n=[v respondsToSelector:@selector(doubleValue)]?[v doubleValue]:5;
    if (!isfinite(n) || n<1) n=1;
    return MIN(n,10080)*60;
}

static void ReadPrefs(void) {
    NSDictionary *p=[NSDictionary dictionaryWithContentsOfFile:PrefPath];
    prefs=[p isKindOfClass:NSDictionary.class]?p:@{};
    id ev=prefs[@"Enabled"];
    enabled=[ev respondsToSelector:@selector(boolValue)] ? [ev boolValue] : YES;

    id v;
    v=prefs[@"MemoryGate"];
    memoryGate=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
    v=prefs[@"MemoryGateMB"];
    memGateMB=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 250;
    if (memGateMB<30) memGateMB=30;
    if (memGateMB>2000) memGateMB=2000;
    v=prefs[@"SkipNowPlaying"];
    skipNowPlaying=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
    v=prefs[@"RespectMemKeeper"];
    respectMemKeeper=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
    v=prefs[@"KeepRecentCount"];
    keepRecent=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 2;
    if (keepRecent<0) keepRecent=0;
    if (keepRecent>5) keepRecent=5;
    v=prefs[@"EmergencyClean"];
    emergencyClean=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
    v=prefs[@"EmergencyVmLevel"];
    emergencyVmLevel=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 2;
    if (emergencyVmLevel<1) emergencyVmLevel=1;
    if (emergencyVmLevel>3) emergencyVmLevel=3;
    v=prefs[@"EmergencyMB"];
    emergencyMB=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 150;
    if (emergencyMB<20) emergencyMB=20;
    if (emergencyMB>1500) emergencyMB=1500;
    v=prefs[@"EmergencyAllApps"];
    emergencyAllApps=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
    v=prefs[@"NightChargeGuard"];
    nightGuard=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
    v=prefs[@"NightStartHour"];
    nightStart=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 23;
    if (nightStart<0) nightStart=0;
    if (nightStart>23) nightStart=23;
    v=prefs[@"NightEndHour"];
    nightEnd=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 7;
    if (nightEnd<0) nightEnd=0;
    if (nightEnd>23) nightEnd=23;
    v=prefs[@"NightTimeoutMin"];
    nightTimeoutMin=[v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 1;
    if (!isfinite(nightTimeoutMin) || nightTimeoutMin<1) nightTimeoutMin=1;
    if (nightTimeoutMin>120) nightTimeoutMin=120;

    memkeeperSet=nil; memkeeperEnabled=NO; memkeeperAllApps=NO;
    if (respectMemKeeper) {
        id mev=(__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("enabled"), CFSTR("com.15set.memkeeper"));
        memkeeperEnabled=[mev respondsToSelector:@selector(boolValue)] && [mev boolValue];
        if (memkeeperEnabled) {
            id all=(__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("allApps"), CFSTR("com.15set.memkeeper"));
            memkeeperAllApps=[all respondsToSelector:@selector(boolValue)] && [all boolValue];
            id arr=(__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("protectApps"), CFSTR("com.15set.memkeeper"));
            if ([arr isKindOfClass:NSArray.class]) memkeeperSet=[NSSet setWithArray:arr];
        }
    }
}

static void LogPrefsDiag(void) {
    @try {
        BOOL exists=[NSFileManager.defaultManager fileExistsAtPath:PrefPath];
        id bl=prefs[@"BlacklistApps"], wh=prefs[@"WhitelistApps"], to=prefs[@"Timeouts"];
        NSUInteger blc=[bl isKindOfClass:NSArray.class]?[bl count]:0;
        NSUInteger whc=[wh isKindOfClass:NSArray.class]?[wh count]:0;
        NSUInteger toc=[to isKindOfClass:NSDictionary.class]?[to count]:0;
        KYALog(@"[KYATimeout] prefs file=%d enabled=%d mode=%@ black=%lu white=%lu timeouts=%lu",
               (int)exists, (int)enabled, WhiteMode()?@"white":@"black",
               (unsigned long)blc,(unsigned long)whc,(unsigned long)toc);
        KYALog(@"[KYATimeout] nightGuard=%d window=%02d-%02d timeout=%.0fmin emergencyAllApps=%d",
               (int)nightGuard, nightStart, nightEnd, nightTimeoutMin, (int)emergencyAllApps);
        KYALog(@"[KYATimeout] memkeeper respect=%d enabled=%d allApps=%d apps=%lu",
               (int)respectMemKeeper,(int)memkeeperEnabled,(int)memkeeperAllApps,
               (unsigned long)(memkeeperSet?memkeeperSet.count:0));
        if (toc) {
            NSMutableString *s=[NSMutableString string];
            [to enumerateKeysAndObjectsUsingBlock:^(id k,id v,BOOL *stop){
                if (s.length>300) { *stop=YES; return; }
                [s appendFormat:@"%@=%@ ",k,v];
            }];
            KYALog(@"[KYATimeout] timeouts %@",s);
        }
    } @catch (__unused NSException *e) {}
}

static void Terminate(NSString *bid, long long pid) {
    void (*bks)(id, unsigned long, BOOL, id) =
        (void (*)(id, unsigned long, BOOL, id))dlsym(RTLD_DEFAULT,"BKSTerminateApplicationForReasonAndReportWithDescription");
    if (bks) {
        bks(bid, 1, NO, @"background timeout");
        KYALog(@"[KYATimeout] terminate requested %@ pid=%lld",bid,pid);
        if (lastTerm && pid>0) lastTerm[bid]=@(pid);
        return;
    }
    id svc=Obj(NSClassFromString(@"FBSSystemService"),@"sharedService");
    SEL sel=NSSelectorFromString(@"terminateApplication:forReason:andReport:withDescription:");
    NSMethodSignature *sig=[svc methodSignatureForSelector:sel];
    if (sig && sig.numberOfArguments==6) {
        NSInvocation *inv=[NSInvocation invocationWithMethodSignature:sig];
        inv.target=svc; inv.selector=sel;
        NSString *desc=@"background timeout"; unsigned long code=1; BOOL rep=NO;
        [inv setArgument:&bid atIndex:2]; [inv setArgument:&code atIndex:3];
        [inv setArgument:&rep atIndex:4]; [inv setArgument:&desc atIndex:5];
        [inv invoke];
        KYALog(@"[KYATimeout] terminate requested via FBSSystemService %@ pid=%lld",bid,pid);
        if (lastTerm && pid>0) lastTerm[bid]=@(pid);
        return;
    }
    KYALog(@"[KYATimeout] no termination API available for %@",bid);
}

// Frontmost app bundle id. Returns:
//   bid string  -> that app is foreground
//   kFrontHome  -> SpringBoard/home screen is foreground (no app foreground)
//   nil         -> unknown (do not time anything this round)
static NSString *FrontState(void) {
    @try {
        id sb=Obj(NSClassFromString(@"SpringBoard"),@"sharedApplication");
        if (sb) {
            id app=Obj(sb,@"_accessibilityFrontMostApplication");
            id bid=Obj(app,@"bundleIdentifier");
            if ([bid isKindOfClass:NSString.class] && [bid length]) return bid;
        }
        id ua=Obj(Obj(NSClassFromString(@"SBUserAgent"),@"sharedUserAgent"),@"foregroundApplicationDisplayID");
        if ([ua isKindOfClass:NSString.class] && [ua length]) return ua;
        if (sb) {
            BOOL hv=NO; BOOL hs=Bool(sb,@"isShowingHomescreen",&hv);
            if (hv && hs) return kFrontHome;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static void CheckTerminations(void) {
    if (!lastTerm || !lastTerm.count) return;
    for (NSString *bid in [lastTerm allKeys]) {
        long long pid=[lastTerm[bid] longLongValue];
        if (!ProcessAlive(pid)) {
            KYALog(@"[KYATimeout] terminate confirmed %@",bid);
            [lastTerm removeObjectForKey:bid];
        } else {
            KYALog(@"[KYATimeout] still alive %@ pid=%lld",bid,pid);
            [lastTerm removeObjectForKey:bid];
        }
    }
}

static NSArray *FBProcesses(void) {
    @try {
        static void *frontBoardHandle=NULL;
        if (!frontBoardHandle) frontBoardHandle=dlopen("/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard",RTLD_LAZY|RTLD_GLOBAL);
        Class cls=NSClassFromString(@"FBProcessManager");
        id mgr=Obj(cls,@"sharedInstance");
        id raw=Obj(mgr,@"allApplicationProcesses");
        return [raw isKindOfClass:NSArray.class]?raw:@[];
    } @catch (__unused NSException *e) { return @[]; }
}
static long long ProcessPIDForBundle(NSString *bid, NSArray *procs) {
    for (id proc in procs) {
        NSString *pbid=Obj(proc,@"bundleIdentifier");
        if (![pbid isKindOfClass:NSString.class] || ![pbid isEqualToString:bid]) continue;
        BOOL v=NO; long long pid=IntVal(proc,@"pid",&v);
        if (v && ProcessAlive(pid)) return pid;
    }
    return 0;
}

static void AppsPoll(NSMutableDictionary *activeSince, NSArray *apps, NSArray *processes, NSString *front, BOOL diag) {
    if (!front) {
        if (diag) KYALog(@"[KYATimeout] front unknown, skip round");
        return;
    }
    KYAMemState mem=ReadMemState();
    BOOL pressure=MemPressure(&mem);
    NSSet *keepSet=RecentKeepSet();
    NSString *nowPlaying=skipNowPlaying ? NowPlayingBundle() : nil;
    BOOL killedThisPoll=NO;
    // 极端压力：不等超时，直接从最久未用的合格 App 开始清，避免内存被吃干
    BOOL emergency = emergencyClean &&
        ((mem.vmLevel>=emergencyVmLevel) || (mem.freeMB<=emergencyMB));
    NSString *emergencyBid=nil;
    long long emergencyPid=0;
    double emergencySince=0;
    if (!bgSince) bgSince=[NSMutableDictionary new];
    NSUInteger allowedCount=0, runningCount=0, bgCount=0, logged=0;
    NSMutableSet *seen = [NSMutableSet setWithCapacity:apps.count];
    for (id app in apps) {
        NSString *bid=Obj(app,@"bundleIdentifier");
        if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
        [seen addObject:bid];
        BOOL allowed=Allowed(bid);
        BOOL emerCand=emergencyClean && EmergencyAllowed(bid);
        if (!allowed && !emerCand) {
            [activeSince removeObjectForKey:bid];
            [bgSince removeObjectForKey:bid];
            continue;
        }
        if (allowed) allowedCount++;

        BOOL pidValid=NO;
        long long pid=IntVal(app,@"pid",&pidValid);
        BOOL alive = pidValid && ProcessAlive(pid);
        if (!alive) {
            pid=ProcessPIDForBundle(bid,processes);
            alive=pid>0;
        }
        if (!alive) { [activeSince removeObjectForKey:bid]; [bgSince removeObjectForKey:bid]; continue; }
        runningCount++;

        BOOL bg = !(front!=nil && ![front isEqualToString:kFrontHome] && [bid isEqualToString:front]);

        if (diag && logged<8) {
            logged++;
            KYALog(@"[KYATimeout] app %@ pid=%lld alive=1 bg=%d front=%@",
                   bid,pid,(int)bg,front);
        }

        if (!bg) { [activeSince removeObjectForKey:bid]; [bgSince removeObjectForKey:bid]; continue; }
        bgCount++;

        // 最近使用的 N 个 App：不清理，且重新计时（再次冷却后仍受内存门控）
        if (keepSet && [keepSet containsObject:bid]) {
            [activeSince removeObjectForKey:bid];
            if (!emerCand) [bgSince removeObjectForKey:bid];
            continue;
        }
        // 正在后台播放音频的 App：不清理
        if (nowPlaying && [nowPlaying isEqualToString:bid]) {
            [activeSince removeObjectForKey:bid];
            if (!emerCand) [bgSince removeObjectForKey:bid];
            continue;
        }

        if (!bgSince[bid]) bgSince[bid]=@(bootTime());

        // 紧急清理候选：无论当前有没有压力都记着后台时长，真正紧急时按“后台最久”选
        if (emerCand) {
            double since=[bgSince[bid] doubleValue];
            if (!emergencyBid || since<emergencySince) {
                emergencyBid=bid; emergencyPid=pid; emergencySince=since;
            }
        }
        if (!allowed) continue;   // 不在定期清理名单里：只参与紧急清理，不设超时

        if (!activeSince[bid]) {
            activeSince[bid]=@(bootTime()+KYADuration(bid));
            KYALog(@"[KYATimeout] deadline set %@ pid=%lld in %.0fs",bid,pid,KYADuration(bid));
        } else {
            double exp=[activeSince[bid] doubleValue];
            if (bootTime() >= exp) {
                if (!pressure) {
                    // 内存宽裕：到期也不杀，保留到期时间；一旦有压力立刻清理
                    double last=[deferLog[bid] doubleValue];
                    if (bootTime()-last>=60) {
                        if (!deferLog) deferLog=[NSMutableDictionary new];
                        deferLog[bid]=@(bootTime());
                        KYALog(@"[KYATimeout] deferred %@ (no pressure: free=%lldMB vm=%d gate=%d gateMB=%d)",
                               bid,mem.freeMB,mem.vmLevel,(int)memoryGate,memGateMB);
                    }
                    continue;
                }
                if (killedThisPoll && memoryGate) continue;  // 压力感知模式：每轮最多清 1 个
                Terminate(bid,pid);
                [activeSince removeObjectForKey:bid];
                [deferLog removeObjectForKey:bid];
                killedThisPoll=YES;
            }
        }
    }
    for (NSString *tracked in [activeSince allKeys]) {
        if (![seen containsObject:tracked]) [activeSince removeObjectForKey:tracked];
    }
    for (NSString *tracked in [bgSince allKeys]) {
        if (![seen containsObject:tracked]) [bgSince removeObjectForKey:tracked];
    }

    // 极端压力：还没到超时时间也要清一个——从最久未用、未被保护的开始
    if (emergency && !killedThisPoll && emergencyBid) {
        KYALog(@"[KYATimeout] emergency clean %@ pid=%lld bg=%.0fs (free=%lldMB vm=%d)",
               emergencyBid,emergencyPid,bootTime()-emergencySince,mem.freeMB,mem.vmLevel);
        Terminate(emergencyBid,emergencyPid);
        [activeSince removeObjectForKey:emergencyBid];
        [bgSince removeObjectForKey:emergencyBid];
        [deferLog removeObjectForKey:emergencyBid];
        killedThisPoll=YES;
    }

    if (diag) {
        KYALog(@"[KYATimeout] poll n=%lu allowed=%lu running=%lu bg=%lu front=%@ mem level=%d%% vm=%d free=%lldMB pressure=%d gate=%d gateMB=%d keepRecent=%d nowPlaying=%@ emergency=%d emerBid=%@ night=%d emeAll=%d",
               (unsigned long)apps.count,(unsigned long)allowedCount,
               (unsigned long)runningCount,(unsigned long)bgCount,front,
               mem.levelPct,mem.vmLevel,mem.freeMB,(int)pressure,(int)memoryGate,memGateMB,keepRecent,nowPlaying?:@"-",
               (int)emergency,emergencyBid?:@"-",(int)sNightActive,(int)emergencyAllApps);
    }
}

static void Poll(void) {
    @autoreleasepool { @try {
        if (!enabled) { [deadlines removeAllObjects]; return; }
        pollTick++;
        BOOL locked=IsLocked();
        // 夜间充电保护：在时间窗口内且正在充电 -> 不看内存门控，按夜间超时清理
        BOOL prevNight=sNightActive;
        sNightActive=nightGuard && InNightWindow() && IsCharging();
        if (sNightActive!=prevNight) {
            [activeSince removeAllObjects];
            [deferLog removeAllObjects];
            KYALog(@"[KYATimeout] night-charge guard %@ (window=%02d-%02d timeout=%.0fmin locked=%d)",
                   sNightActive?@"ON":@"OFF", nightStart, nightEnd, nightTimeoutMin, (int)locked);
        }
        // 夜间保护 15 秒；有压力 5 秒；锁屏 60 秒；空闲 30 秒。
        KYAMemState state=ReadMemState();
        BOOL pressured=MemPressure(&state);
        int interval=sNightActive?15:(locked?60:(pressured?5:30));
        if (pollTimer) {
            uint64_t ns=(uint64_t)interval*NSEC_PER_SEC;
            dispatch_source_set_timer(pollTimer, dispatch_time(DISPATCH_TIME_NOW,(int64_t)ns), ns, (uint64_t)NSEC_PER_SEC);
        }
        BOOL diag=NO;
        if (pollTick==1) diag=YES;
        else if (++diagTick>=10) { diagTick=0; diag=YES; }

        CheckTerminations();
        if (locked && !sNightActive) return;   // 锁屏且非夜间保护时跳过枚举，省电

        // 只枚举正在运行的进程（通常个位数），避免每轮扫描 263 个已安装 App。
        NSArray *processes=FBProcesses();
        NSArray *apps=processes;
        if (!processes.count) {
            // FrontBoard 暂不可用时退回 SpringBoard 应用列表。
            id ctl=Obj(NSClassFromString(@"SBApplicationController"),@"sharedInstance");
            apps=ctl ? Obj(ctl,@"allApplications") : nil;
        }
        if (diag) KYALog(@"[KYATimeout] FBProcessManager=%d runningProcesses=%lu",
                         (int)(NSClassFromString(@"FBProcessManager")!=Nil),(unsigned long)processes.count);
        if (![apps isKindOfClass:NSArray.class] || !apps.count) {
            if (diag) KYALog(@"[KYATimeout] no running apps");
            return;
        }
        NSString *front=FrontState();
        if (!front && locked) front=kFrontHome;   // 锁屏且识别不到前台时，按回到桌面处理
        BumpRecent(front);
        AppsPoll(deadlines,apps,processes,front,diag);
    } @catch (__unused NSException *e) { KYALog(@"[KYATimeout] poll exception"); } }
}

static void StartPoll(void) {
    if (pollTimer) return;
    pollTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    if (!pollTimer) return;
    dispatch_source_set_timer(pollTimer,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),15*NSEC_PER_SEC,2*NSEC_PER_SEC);
    dispatch_source_set_event_handler(pollTimer,^{ Poll(); });
    dispatch_resume(pollTimer);
}

static NSString *RuleSignature(void) {
    id w=prefs[@"WhitelistMode"];
    id wl=prefs[@"WhitelistApps"], bl=prefs[@"BlacklistApps"], to=prefs[@"Timeouts"];
    return [NSString stringWithFormat:@"%@|%@|%@|%@",
            w ? [w description] : @"-",
            wl ? [wl description] : @"-",
            bl ? [bl description] : @"-",
            to ? [to description] : @"-"];
}

static void ReloadNotify(CFNotificationCenterRef c,void *o,CFStringRef n,const void *obj,CFDictionaryRef info) {
    (void)c;(void)o;(void)n;(void)obj;(void)info;
    dispatch_async(dispatch_get_main_queue(),^{
        NSString *sigBefore=RuleSignature();
        ReadPrefs();
        NSString *sigAfter=RuleSignature();
        // 只有名单/模式/超时规则变化时才清空计时；改内存阈值等无关开关不会重置倒计时。
        if (![sigBefore isEqualToString:sigAfter]) {
            [deadlines removeAllObjects];
            [deferLog removeAllObjects];
            [bgSince removeAllObjects];
        }
        if (!enabled) {
            [lastTerm removeAllObjects];
            // Do not keep waking SpringBoard every 15 seconds while disabled.
            if (pollTimer) {
                dispatch_source_cancel(pollTimer);
                pollTimer = nil;
            }
        } else {
            StartPoll();
        }
        KYALog(@"[KYATimeout] reload enabled=%d",enabled);
        LogPrefsDiag();
        pollTick=0; diagTick=0;
        if (enabled) Poll();
    });
}

__attribute__((constructor)) static void Load(void) {
    dispatch_async(dispatch_get_main_queue(),^{ @autoreleasepool { @try {
        NSOperatingSystemVersion v=NSProcessInfo.processInfo.operatingSystemVersion;
        if (v.majorVersion!=15) return;
        deadlines=[NSMutableDictionary new];
        lastTerm=[NSMutableDictionary new];
        deferLog=[NSMutableDictionary new];
        bgSince=[NSMutableDictionary new];
        recentOrder=[NSMutableArray array];
        long long ps=SysctlLL("hw.pagesize");
        if (ps>0) kyaPageSize=ps;
        notify_register_check("com.apple.springboard.lockstate",&lockToken);
        ReadPrefs();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),NULL,ReloadNotify,
            CFSTR("com.king.killyourapps/ReloadPrefs"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        KYALog(@"[KYATimeout] loaded poll enabled=%d",enabled);
        LogPrefsDiag();
        if (enabled) {
            StartPoll();
            Poll();
        }
    } @catch (__unused NSException *e) { KYALog(@"[KYATimeout] load exception"); } } });
}
