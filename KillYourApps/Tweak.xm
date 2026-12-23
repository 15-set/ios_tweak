#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>

static NSString *const PrefPath=@"/var/mobile/Library/Preferences/com.king.killyourapps.plist";
static NSString *const LogPath=@"/var/mobile/Documents/KillYourApps_log.txt";

static NSMutableDictionary *deadlines;   // bid -> expiry (seconds since boot, double)
static dispatch_source_t pollTimer;
static BOOL enabled=NO;
static NSDictionary *prefs;
static unsigned long pollTick=0;
static unsigned long diagTick=0;

static double bootTime(void) {
    static mach_timebase_info_data_t t;
    if (!t.denom) mach_timebase_info(&t);
    return (double)mach_continuous_time()*t.numer/t.denom/1e9;
}

static void KYALog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);
static void KYALog(NSString *fmt, ...) {
    @try {
        va_list args; va_start(args, fmt);
        NSString *msg=[[NSString alloc] initWithFormat:fmt arguments:args];
        va_end(args);
        NSDateFormatter *df=[NSDateFormatter new];
        df.dateFormat=@"HH:mm:ss";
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

static BOOL Protected(NSString *bid) {
    return ![bid isKindOfClass:NSString.class] || !bid.length ||
        [bid hasPrefix:@"com.apple."] || [bid hasPrefix:@"system"] ||
        [bid isEqualToString:@"com.opa334.Dopamine"] ||
        [bid isEqualToString:@"com.roothide.Dopamine"] ||
        [bid isEqualToString:@"com.king.killyourapps"];
}
static BOOL Allowed(NSString *bid) {
    if (!enabled || Protected(bid)) return NO;
    BOOL white=[prefs[@"WhitelistMode"] respondsToSelector:@selector(boolValue)] && [prefs[@"WhitelistMode"] boolValue];
    NSString *listKey=white?@"WhitelistApps":@"BlacklistApps";
    id list=prefs[listKey]; BOOL selected=[list isKindOfClass:NSArray.class] && [list containsObject:bid];
    return white?selected:!selected;
}
static double KYADuration(NSString *bid) {
    id map=prefs[@"Timeouts"], v=[map isKindOfClass:NSDictionary.class]?map[bid]:nil;
    double n=[v respondsToSelector:@selector(doubleValue)]?[v doubleValue]:1;
    if (!isfinite(n) || n<1) n=1;
    return MIN(n,10080)*60;
}

static void ReadPrefs(void) {
    NSDictionary *p=[NSDictionary dictionaryWithContentsOfFile:PrefPath];
    prefs=[p isKindOfClass:NSDictionary.class]?p:@{};
    id ev=prefs[@"Enabled"];
    enabled=[ev respondsToSelector:@selector(boolValue)] ? [ev boolValue] : YES;
}

static void LogPrefsDiag(void) {
    @try {
        BOOL exists=[NSFileManager.defaultManager fileExistsAtPath:PrefPath];
        id wl=prefs[@"WhitelistMode"];
        id bl=prefs[@"BlacklistApps"], wh=prefs[@"WhitelistApps"], to=prefs[@"Timeouts"];
        NSUInteger blc=[bl isKindOfClass:NSArray.class]?[bl count]:0;
        NSUInteger whc=[wh isKindOfClass:NSArray.class]?[wh count]:0;
        NSUInteger toc=[to isKindOfClass:NSDictionary.class]?[to count]:0;
        KYALog(@"[KYATimeout] prefs file=%d enabled=%d mode=%@ black=%lu white=%lu timeouts=%lu",
               (int)exists, (int)enabled,
               ([wl respondsToSelector:@selector(boolValue)] && [wl boolValue])?@"white":@"black",
               (unsigned long)blc,(unsigned long)whc,(unsigned long)toc);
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

static void Terminate(NSString *bid) {
    void (*bks)(id, unsigned long, BOOL, id) =
        (void (*)(id, unsigned long, BOOL, id))dlsym(RTLD_DEFAULT,"BKSTerminateApplicationForReasonAndReportWithDescription");
    if (bks) {
        bks(bid, 1, NO, @"background timeout");
        KYALog(@"[KYATimeout] terminate requested %@",bid); return;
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
        KYALog(@"[KYATimeout] terminate requested via FBSSystemService %@",bid); return;
    }
    KYALog(@"[KYATimeout] no termination API available for %@",bid);
}

// Frontmost app bundle id (iOS 15 SpringBoard).
static NSString *FrontmostBID(void) {
    @try {
        id sb=Obj(NSClassFromString(@"SpringBoard"),@"sharedApplication");
        if (!sb) return nil;
        id app=Obj(sb,@"_accessibilityFrontMostApplication");
        id bid=Obj(app,@"bundleIdentifier");
        if ([bid isKindOfClass:NSString.class] && [bid length]) return bid;
    } @catch (__unused NSException *e) {}
    return nil;
}

static void AppsPoll(NSMutableDictionary *activeSince, NSArray *apps, NSString *front, BOOL diag) {
    NSUInteger allowedCount=0, bgCount=0, logged=0;
    for (id app in apps) {
        NSString *bid=Obj(app,@"bundleIdentifier");
        if (!bid) continue;
        if (!Allowed(bid)) continue;
        allowedCount++;

        BOOL runningValid=NO;
        BOOL running=Bool(app,@"isRunning",&runningValid);

        id scene=Obj(app,@"mainScene");
        id settings=Obj(scene,@"settings");
        BOOL bgValid=NO;
        BOOL bg=Bool(settings,@"isBackgrounded",&bgValid);

        // Fallback: compare with the frontmost application.
        if (!bgValid && front) {
            bg = ![bid isEqualToString:front];
            bgValid = YES;
        }

        if (diag && logged<12) {
            logged++;
            KYALog(@"[KYATimeout] app %@ running=%d(%d) bg=%d(%d) front=%@",
                   bid,(int)running,(int)runningValid,(int)bg,(int)bgValid,front?:@"-");
        }

        if (!runningValid) running=YES; // assume running unless proven otherwise

        if (!bgValid) continue;
        if (!bg) { [activeSince removeObjectForKey:bid]; continue; }
        bgCount++;

        if (!activeSince[bid]) {
            activeSince[bid]=@(bootTime()+KYADuration(bid));
            KYALog(@"[KYATimeout] deadline set %@ in %.0fs",bid,KYADuration(bid));
        } else {
            double exp=[activeSince[bid] doubleValue];
            if (bootTime() >= exp) {
                Terminate(bid);
                [activeSince removeObjectForKey:bid];
            }
        }
    }
    if (diag) {
        KYALog(@"[KYATimeout] poll apps=%lu allowed=%lu bg=%lu front=%@",
               (unsigned long)apps.count,(unsigned long)allowedCount,
               (unsigned long)bgCount,front?:@"-");
    }
}

static void Poll(void) {
    @autoreleasepool { @try {
        if (!enabled) { [deadlines removeAllObjects]; return; }
        pollTick++;
        BOOL diag=NO;
        if (pollTick==1) diag=YES;
        else if (++diagTick>=4) { diagTick=0; diag=YES; }

        id ctl=Obj(NSClassFromString(@"SBApplicationController"),@"sharedInstance");
        if (!ctl) { if (diag) KYALog(@"[KYATimeout] no SBApplicationController"); return; }
        NSArray *apps=Obj(ctl,@"allApplications");
        if (![apps isKindOfClass:NSArray.class] || !apps.count) {
            if (diag) KYALog(@"[KYATimeout] no apps to inspect (%lu)",(unsigned long)([apps isKindOfClass:NSArray.class]?apps.count:0));
            return;
        }
        NSString *front=FrontmostBID();
        AppsPoll(deadlines,apps,front,diag);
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
        if (!enabled) [deadlines removeAllObjects];
        KYALog(@"[KYATimeout] reload enabled=%d",enabled);
        LogPrefsDiag();
        pollTick=0; diagTick=0;
        Poll();
    });
}

__attribute__((constructor)) static void Load(void) {
    dispatch_async(dispatch_get_main_queue(),^{ @autoreleasepool { @try {
        NSOperatingSystemVersion v=NSProcessInfo.processInfo.operatingSystemVersion;
        if (v.majorVersion!=15) return;
        deadlines=[NSMutableDictionary new];
        ReadPrefs();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),NULL,ReloadNotify,
            CFSTR("com.king.killyourapps/ReloadPrefs"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        KYALog(@"[KYATimeout] loaded poll enabled=%d",enabled);
        LogPrefsDiag();
        StartPoll();
        Poll();
    } @catch (__unused NSException *e) { KYALog(@"[KYATimeout] load exception"); } } });
}