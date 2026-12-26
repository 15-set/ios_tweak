#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>
#import <signal.h>
#import <errno.h>
#import <unistd.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <notify.h>
#import <time.h>
// 不直接 include IOKit 头文件（不同 runner 的 SDK 头文件路径不一致），自己声明需要的 C 符号
#ifdef __cplusplus
extern "C" {
#endif
extern CFTypeRef IOPSCopyPowerSourcesInfo(void);
extern CFArrayRef IOPSCopyPowerSourcesList(CFTypeRef blob);
extern CFDictionaryRef IOPSGetPowerSourceDescription(CFTypeRef blob, CFTypeRef ps);
#ifdef __cplusplus
}
#endif
#define kKYAIOPowerSourceStateKey CFSTR("Power Source State")
#define kKYAIOPACPowerValue CFSTR("AC Power")

static NSString *const PrefPath=@"/var/mobile/Library/Preferences/com.king.killyourapps.plist";
static NSString *const LogPath=@"/var/mobile/Documents/KillYourApps_log.txt";
static NSString *const kFrontHome=@"@home";

static NSMutableDictionary *lastTerm;    // bid -> pid (NSNumber) awaiting confirmation
static dispatch_source_t pollTimer;
static BOOL enabled=NO;
static NSDictionary *prefs;
static unsigned long pollTick=0;
static unsigned long diagTick=0;
static NSMutableArray *trimDiagApps;
static NSMutableArray *trimDiagTokens;
static NSMutableDictionary *trimDiagBySlot;

static NSMutableArray *recentOrder;      // recent foreground bundles, newest first
static BOOL skipNowPlaying=YES;
static int keepRecent=2;                 // keep the N most recently used apps
static int lockToken=0;                  // com.apple.springboard.lockstate
static BOOL nightGuard=NO;               // night charging guard
static int nightStart=23, nightEnd=7;    // hours (0-23), window may cross midnight
static double nightTimeoutMin=1;         // timeout for all eligible apps at night
static BOOL sNightActive=NO;             // computed each poll
static BOOL nightCleanProtected=NO;      // night-only opt-in for ProtectedApps
static BOOL pressureGuard=NO;
static int pressureWarnMB=250, pressureEmergencyMB=100, pressureResumeMB=350;
static BOOL pressureActive=NO;
static int pressureLowSamples=0, pressureSafeSamples=0;
static double lastPressureAction=0, lastPressureDiag=0;
static NSMutableDictionary *bgSince;     // bid -> [pid, first background timestamp]
static double bootTime(void) {
    static mach_timebase_info_data_t t;
    if (!t.denom) mach_timebase_info(&t);
    return (double)mach_continuous_time()*t.numer/t.denom/1e9;
}

static BOOL IsLocked(void) {
    if (!lockToken) return NO;
    uint64_t state=0;
    if (notify_get_state(lockToken,&state)!=NOTIFY_STATUS_OK) return NO;
    return state!=0;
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
            CFStringRef st=(CFStringRef)CFDictionaryGetValue(desc,kKYAIOPowerSourceStateKey);
            if (st && CFEqual(st,kKYAIOPACPowerValue)) charging=YES;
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

static NSArray *SelectedTrimApps(void) {
    id value=prefs[@"TrimEnabledApps"];
    if ([value isKindOfClass:NSArray.class]) return value;
    NSMutableArray *legacy=[NSMutableArray array];
    if ([prefs[@"TrimDY"] boolValue]) [legacy addObject:@"com.ss.iphone.ugc.aweme.lite"];
    if ([prefs[@"TrimQQ"] boolValue]) [legacy addObject:@"com.tencent.mqq"];
    return legacy;
}
static uint32_t KYABundleHash(NSString *s) {
    uint32_t h=2166136261u;
    for (NSUInteger k=0;k<s.length;k++) { unichar c=[s characterAtIndex:k]; h=(h^((c>>8)&255))*16777619u; h=(h^(c&255))*16777619u; }
    return h;
}
static void PublishTrimState(NSString *bid, BOOL on) {
    if (![bid isKindOfClass:NSString.class] || !bid.length) return;
    char name[160]; snprintf(name,sizeof(name),"com.king.killyourapps.trim.enabled.%08x",KYABundleHash(bid));
    int token=-1;
    if (notify_register_check(name,&token)==NOTIFY_STATUS_OK) { notify_set_state(token,on?1:0); notify_post(name); notify_cancel(token); }
}
static void PublishAllTrimStates(void) {
    NSSet *selected=[NSSet setWithArray:SelectedTrimApps()];
    id ctl=Obj(NSClassFromString(@"SBApplicationController"),@"sharedInstance");
    NSArray *apps=Obj(ctl,@"allApplications");
    for (id app in apps) {
        NSString *bid=Obj(app,@"bundleIdentifier");
        if ([bid isKindOfClass:NSString.class]) PublishTrimState(bid,enabled && [selected containsObject:bid]);
    }
}
static void StopTrimDiagnostics(void) {
    for (NSNumber *n in trimDiagTokens) notify_cancel(n.intValue);
    trimDiagTokens=[NSMutableArray array];
    trimDiagApps=[NSMutableArray array];
    trimDiagBySlot=[NSMutableDictionary dictionary];
}
static void StartTrimDiagnostics(void) {
    StopTrimDiagnostics();
    NSArray *selected=[SelectedTrimApps() sortedArrayUsingSelector:@selector(compare:)];
    for (NSUInteger i=0;i<selected.count && i<128;i++) {
        id value=selected[i];
        if (![value isKindOfClass:NSString.class] || ![value length]) continue;
        NSString *bid=value;
        [trimDiagApps addObject:bid];
        uint32_t hash=2166136261u;
        for (NSUInteger k=0;k<bid.length;k++) { unichar c=[bid characterAtIndex:k]; hash=(hash^((c>>8)&255))*16777619u; hash=(hash^(c&255))*16777619u; }
        int slot=(int)(hash%65520)+1, token=0;
        trimDiagBySlot[@(slot)]=bid;
        int configToken=-1;
        char configName[160]; snprintf(configName,sizeof(configName),"com.king.killyourapps.trim.enabled.%08x",hash);
        if (notify_register_check(configName,&configToken)==NOTIFY_STATUS_OK) {
            uint64_t state=enabled ? 1 : 0;
            notify_set_state(configToken,state);
            notify_post(configName);
        }
        for (int ch=0;ch<4;ch++) {
            char name[160]; snprintf(name,sizeof(name),"com.king.killyourapps.trimdiag.%d.%d",slot,ch);
            uint32_t rc=notify_register_dispatch(name,&token,dispatch_get_main_queue(),^(int t){
                if (!enabled) return;
                uint64_t x=0; if (notify_get_state(t,&x)!=NOTIFY_STATUS_OK) return;
                NSString *app=trimDiagBySlot[@(slot)];
                if (!app) return;
                if (!ch) KYALog(@"[KYATrim] %@ 模块已加载：%@",app,x?@"开":@"关或未选择");
                else if (ch==3) {
                    uint64_t before=x>>48, after=(x>>32)&65535, amount=(x>>16)&65535, elapsed=x&65535;
                    NSString *m=(before==65535||after==65535)?@"采样不可用":[NSString stringWithFormat:@"%.3f → %.3f MiB，变化 %+.3f MiB",before/8.,after/8.,(double)((int64_t)after-(int64_t)before)/8.];
                    KYALog(@"[KYATrim] %@ 已执行，占用 %@，分配器报告 %llu KiB，耗时 %.2f ms",app,m,(unsigned long long)amount,(double)elapsed/100.);
                } else {
                    NSArray *reasons=@[@"",@"未选择",@"整理中",@"本进程已停用",@"前台不足20秒",@"近120秒无内存警告",@"10分钟冷却中",@"",@"错过后台执行窗口",@"设备过热",@"接口不可用"];
                    if (x<reasons.count && x>0) KYALog(@"[KYATrim] %@ 进入后台 跳过：%@",app,reasons[x]);
                }
            });
            if (rc) KYALog(@"[KYATrim] diagnostic listener failed slot=%d channel=%d",slot,ch);
            else [trimDiagTokens addObject:@(token)];
        }
    }
}

static BOOL IsProtectedListApp(NSString *bid) {
    id protectedApps=prefs[@"ProtectedApps"];
    return [protectedApps isKindOfClass:NSArray.class] && [protectedApps containsObject:bid];
}

static BOOL Protected(NSString *bid) {
    if (![bid isKindOfClass:NSString.class] || !bid.length) return YES;
    if ([bid hasPrefix:@"com.apple."] || [bid hasPrefix:@"system"] ||
        [bid hasPrefix:@"com.opa334."] || [bid hasPrefix:@"com.roothide."] ||
        [bid isEqualToString:@"com.king.killyourapps"] ||
        [bid isEqualToString:@"com.15set.memkeeper"]) return YES;
    if (IsProtectedListApp(bid) && !(sNightActive && nightCleanProtected)) return YES;
    return NO;
}
static void ReadPrefs(void) {
    NSDictionary *p=[NSDictionary dictionaryWithContentsOfFile:PrefPath];
    prefs=[p isKindOfClass:NSDictionary.class]?p:@{};
    id ev=prefs[@"Enabled"];
    enabled=[ev respondsToSelector:@selector(boolValue)] ? [ev boolValue] : YES;
    NSArray *trimApps=[prefs[@"TrimEnabledApps"] isKindOfClass:NSArray.class] ? prefs[@"TrimEnabledApps"] : @[];
    if (enabled && trimApps.count) KYALog(@"[KYATrim] beta49 selectedApps=%lu",(unsigned long)trimApps.count);

    id v;
    v=prefs[@"SkipNowPlaying"];
    skipNowPlaying=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES;
    v=prefs[@"KeepRecentCount"];
    keepRecent=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 2;
    if (keepRecent<0) keepRecent=0;
    if (keepRecent>5) keepRecent=5;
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
    v=prefs[@"NightCleanProtected"];
    nightCleanProtected=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
    v=prefs[@"PressureGuard"];
    pressureGuard=[v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO;
    v=prefs[@"PressureWarnMB"];
    pressureWarnMB=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 250;
    if (pressureWarnMB<100) pressureWarnMB=100; if (pressureWarnMB>1000) pressureWarnMB=1000;
    v=prefs[@"PressureEmergencyMB"];
    pressureEmergencyMB=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 100;
    if (pressureEmergencyMB<50) pressureEmergencyMB=50; if (pressureEmergencyMB>pressureWarnMB) pressureEmergencyMB=pressureWarnMB;
    v=prefs[@"PressureResumeMB"];
    pressureResumeMB=[v respondsToSelector:@selector(intValue)] ? [v intValue] : 350;
    if (pressureResumeMB<=pressureWarnMB) pressureResumeMB=pressureWarnMB+100;
}


static BOOL NightAllowed(void) {
    return enabled && nightGuard && InNightWindow() && IsCharging();
}
static int AvailableMemoryMB(void) {
    uint64_t pages=0; size_t len=sizeof(pages);
    if (sysctlbyname("vm.page_free_count",&pages,&len,NULL,0)!=0) return -1;
    uint64_t purge=0; len=sizeof(purge);
    if (sysctlbyname("vm.page_purgeable_count",&purge,&len,NULL,0)==0) pages+=purge;
    long pageSize=sysconf(_SC_PAGESIZE); if (pageSize<=0) pageSize=16384;
    return (int)((pages*(uint64_t)pageSize)/(1024*1024));
}
static int VMPressureLevel(void) {
    int level=0; size_t len=sizeof(level);
    if (sysctlbyname("kern.memorystatus_vm_pressure_level",&level,&len,NULL,0)!=0) return -1;
    return level;
}
static void ResetPressureState(void) {
    pressureActive=NO; pressureLowSamples=0; pressureSafeSamples=0;
}
static void ResetNight(void) {
    [bgSince removeAllObjects];
    [recentOrder removeAllObjects];
    [lastTerm removeAllObjects];
    sNightActive=NO;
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

static void AppsPoll(NSArray *apps, NSArray *processes, NSString *front, BOOL diag) {
    if (!front) {
        if (diag) KYALog(@"[KYATimeout] front unknown, skip round");
        return;
    }
    NSSet *keepSet=RecentKeepSet();
    NSString *nowPlaying=skipNowPlaying ? NowPlayingBundle() : nil;
    NSString *candBid=nil;
    long long candPid=0;
    double candSince=0;
    if (!bgSince) bgSince=[NSMutableDictionary new];
    NSUInteger logged=0;
    NSMutableSet *seen=[NSMutableSet setWithCapacity:apps.count];
    for (id app in apps) {
        NSString *bid=Obj(app,@"bundleIdentifier");
        if (![bid isKindOfClass:NSString.class] || !bid.length) continue;
        [seen addObject:bid];
        if (Protected(bid)) { [bgSince removeObjectForKey:bid]; continue; }

        BOOL pidValid=NO;
        long long pid=IntVal(app,@"pid",&pidValid);
        BOOL alive=pidValid && ProcessAlive(pid);
        if (!alive) {
            pid=ProcessPIDForBundle(bid,processes);
            alive=pid>0;
        }
        if (!alive) { [bgSince removeObjectForKey:bid]; continue; }

        BOOL bg = !(front!=nil && ![front isEqualToString:kFrontHome] && [bid isEqualToString:front]);
        if (diag && logged<8) {
            logged++;
            KYALog(@"[KYATimeout] app %@ pid=%lld alive=1 bg=%d front=%@",
                   bid,pid,(int)bg,front);
        }
        if (!bg) { [bgSince removeObjectForKey:bid]; continue; }

        NSArray *record=bgSince[bid];
        if (!record || [record[0] longLongValue]!=pid)
            bgSince[bid]=@[@(pid),@(bootTime())];
        if ([keepSet containsObject:bid]) continue;
        if (nowPlaying && [nowPlaying isEqualToString:bid]) continue;

        double since=[bgSince[bid][1] doubleValue];
        if (!candBid || since<candSince) {
            candBid=bid; candPid=pid; candSince=since;
        }
    }
    for (NSString *tracked in [bgSince allKeys]) {
        if (![seen containsObject:tracked]) [bgSince removeObjectForKey:tracked];
    }


    if (!candBid) return;
    double bgAge=bootTime()-candSince;
    BOOL night=sNightActive;
    int nowFree=pressureActive ? AvailableMemoryMB() : -1;
    int nowVM=pressureActive ? VMPressureLevel() : -1;
    BOOL emergency=pressureActive && ((nowVM>=3) || (nowFree>=0 && nowFree<=pressureEmergencyMB));
    if (night && bgAge<nightTimeoutMin*60.0) return;
    if (!night && (!pressureActive || bgAge<60.0 || bootTime()-lastPressureAction<(emergency?10.0:30.0))) return;
    NSString *current=FrontState();
    if ((!current && !IsLocked()) || [current isEqualToString:candBid]) return;
    if (!ProcessAlive(candPid) || night && !NightAllowed()) return;
    if (!night) lastPressureAction=bootTime();
    KYALog(@"[KYATimeout] %@ %@ pid=%lld bg=%.0fs",night?@"night clean":(emergency?@"pressure emergency clean":@"pressure clean"),candBid,candPid,bgAge);
    Terminate(candBid,candPid);
    [bgSince removeObjectForKey:candBid];
}
static void Poll(void) {
    @autoreleasepool { @try {
        if (!enabled || (!nightGuard && !pressureGuard) || !pollTimer) return;
        BOOL window=InNightWindow();
        BOOL active=nightGuard && window && IsCharging();
        int freeMB=pressureGuard ? AvailableMemoryMB() : -1;
        int vm=pressureGuard ? VMPressureLevel() : -1;
        BOOL sampleValid=(freeMB>=0 || vm>=0);
        BOOL low=pressureGuard && sampleValid && ((freeMB>=0 && freeMB<=pressureWarnMB) || (vm>=0 && vm>=2));
        BOOL severe=pressureGuard && sampleValid && ((freeMB>=0 && freeMB<=pressureEmergencyMB) || (vm>=0 && vm>=3));
        if (pressureGuard) {
            if (low) { pressureLowSamples++; pressureSafeSamples=0; if (severe || pressureLowSamples>=2) pressureActive=YES; }
            else if (pressureActive && sampleValid && (freeMB<0 || freeMB>=pressureResumeMB) && (vm<0 || vm<=1) && ((freeMB>=pressureResumeMB) || (freeMB<0 && vm>=0 && vm<=1))) {
                if (++pressureSafeSamples>=3) ResetPressureState();
            } else if (pressureActive) pressureSafeSamples=0;
            else pressureLowSamples=0;
            double now=bootTime();
            if (now-lastPressureDiag>=60.0) { KYALog(@"[KYATimeout] pressure sample free=%dMB vm=%d active=%d lowSamples=%d",freeMB,vm,(int)pressureActive,pressureLowSamples); lastPressureDiag=now; }
        } else ResetPressureState();
        uint64_t ns=(uint64_t)((active || pressureGuard || pressureActive)?15:(window?60:900))*NSEC_PER_SEC;
        if (!window && nightGuard && !pressureGuard) {
            time_t now=time(NULL);
            struct tm t;
            if (localtime_r(&now,&t)) {
                int delta=(nightStart+24-t.tm_hour)%24*3600-t.tm_min*60-t.tm_sec;
                if (delta>0 && delta<900) ns=(uint64_t)delta*NSEC_PER_SEC;
            }
        }
        dispatch_source_set_timer(pollTimer,dispatch_time(DISPATCH_TIME_NOW,(int64_t)ns),ns,NSEC_PER_SEC);
        if (active!=sNightActive) KYALog(@"[KYATimeout] night guard %d",(int)active);
        if (!active && !pressureActive) { if (sNightActive) ResetNight(); return; }
        sNightActive=active;
        pollTick++;
        BOOL locked=IsLocked();
        BOOL diag=NO;
        if (pollTick==1) diag=YES;
        else if (++diagTick>=10) { diagTick=0; diag=YES; }

        CheckTerminations();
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
        AppsPoll(apps,processes,front,diag);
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

static void ReloadNotify(CFNotificationCenterRef c,void *o,CFStringRef n,const void *obj,CFDictionaryRef info) {
    (void)c;(void)o;(void)n;(void)obj;(void)info;
    dispatch_async(dispatch_get_main_queue(),^{
        ReadPrefs();
        PublishAllTrimStates();
        StartTrimDiagnostics();
        ResetNight();
        if (!enabled || (!nightGuard && !pressureGuard) || (nightGuard && nightStart==nightEnd && !pressureGuard)) {
            if (pollTimer) { dispatch_source_cancel(pollTimer); pollTimer=nil; }
            ResetPressureState();
            ResetNight();
        } else StartPoll();
        KYALog(@"[KYATimeout] reload enabled=%d pressureGuard=%d",enabled,(int)pressureGuard);
        pollTick=0; diagTick=0;
        if (enabled) Poll();
    });
}

__attribute__((constructor)) static void Load(void) {
    dispatch_async(dispatch_get_main_queue(),^{ @autoreleasepool { @try {
        NSOperatingSystemVersion v=NSProcessInfo.processInfo.operatingSystemVersion;
        if (v.majorVersion!=15) return;
        lastTerm=[NSMutableDictionary new];
        bgSince=[NSMutableDictionary new];
        recentOrder=[NSMutableArray array];
        notify_register_check("com.apple.springboard.lockstate",&lockToken);
        ReadPrefs();
        PublishAllTrimStates();
        StartTrimDiagnostics();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),NULL,ReloadNotify,
            CFSTR("com.king.killyourapps/ReloadPrefs"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        KYALog(@"[KYATimeout] loaded poll enabled=%d",enabled);
        if (enabled && (pressureGuard || (nightGuard && nightStart!=nightEnd))) {
            StartPoll();
            Poll();
        }
    } @catch (__unused NSException *e) { KYALog(@"[KYATimeout] load exception"); } } });
}
