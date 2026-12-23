#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>
#import <dlfcn.h>

// Original beta, no code from the supplied binary is included.
static NSString *const Path=@"/var/mobile/Library/Preferences/com.king.killyourapps.plist";
static NSMutableDictionary *deadlines;
static NSMapTable<NSString *,id> *scenes;
static NSDictionary *prefs;
static dispatch_source_t timer;
static BOOL enabled=NO, supported=NO;
static NSUInteger generation=0;
static double TimeNow(void) {
    static mach_timebase_info_data_t t;
    if (!t.denom) mach_timebase_info(&t);
    return (double)mach_continuous_time()*t.numer/t.denom/1e9;
}
static id Obj(id o, NSString *s) {
    SEL sel=NSSelectorFromString(s);
    if (!o || ![o respondsToSelector:sel]) return nil;
    NSMethodSignature *sig=[o methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments!=2 || sig.methodReturnType[0]!='@') return nil;
    return ((id(*)(id,SEL))objc_msgSend)(o,sel);
}
static BOOL Bool(id o,NSString *s,BOOL *valid) {
    SEL sel=NSSelectorFromString(s); *valid=NO;
    if (!o || ![o respondsToSelector:sel]) return NO;
    NSMethodSignature *sig=[o methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments!=2 || !strchr("Bc",sig.methodReturnType[0])) return NO;
    *valid=YES; return ((BOOL(*)(id,SEL))objc_msgSend)(o,sel);
}
static BOOL Protected(NSString *bid) {
    return ![bid isKindOfClass:NSString.class] || !bid.length ||
        [bid hasPrefix:@"com.apple."] || [bid hasPrefix:@"system"] ||
        [bid isEqualToString:@"com.opa334.Dopamine"] ||
        [bid isEqualToString:@"com.roothide.Dopamine"];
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
static NSString *const LogPath=@"/var/mobile/Documents/KillYourApps_log.txt";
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
        if ([h offsetInFile] > 200000) {
            [h closeFile];
            NSString *all=[NSString stringWithContentsOfFile:LogPath encoding:NSUTF8StringEncoding error:nil];
            NSArray *ls=[all componentsSeparatedByString:@"\n"];
            NSUInteger st=ls.count>100?ls.count-100:0;
            NSString *tail=[[ls subarrayWithRange:NSMakeRange(st,ls.count-st)] componentsJoinedByString:@"\n"];
            [tail writeToFile:LogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        [h closeFile];
    } @catch (__unused NSException *e) {}
}
static void StopTimer(void) {
    generation++;
    if (timer) { dispatch_source_cancel(timer); timer=nil; }
}
static void Fault(void) {
    enabled=NO; StopTimer(); [deadlines removeAllObjects]; [scenes removeAllObjects];
    KYALog(@"[KYATimeout] protection: disabled after private API/configuration exception");
}
static BOOL HasForeground(NSString *bid, BOOL *certain) {
    *certain=NO; BOOL seen=NO;
    for (NSString *key in scenes.keyEnumerator.allObjects) {
        id scene=[scenes objectForKey:key];
        NSString *b=Obj(Obj(scene,@"clientProcess"),@"bundleIdentifier");
        if (![b isEqual:bid]) continue;
        BOOL valid=NO; BOOL background=Bool(Obj(scene,@"settings"),@"isBackgrounded",&valid);
        if (!valid) continue; // stale/unreadable scene: keep scanning
        seen=YES; if (!background) { *certain=YES; return YES; }
    }
    *certain=seen; return NO;
}
static BOOL RequestTermination(NSString *bid) {
    if (!Allowed(bid)) return NO;
    BOOL certain=NO;
    if (HasForeground(bid,&certain) || !certain) {
        KYALog(@"[KYATimeout] skip %@ (foreground or unconfirmed scenes)",bid); return NO;
    }
    // Primary: BackBoardServices C export, the standard kill path on iOS 15.
    void (*bksKill)(id, unsigned long, BOOL, id) =
        (void (*)(id, unsigned long, BOOL, id))dlsym(RTLD_DEFAULT,"BKSTerminateApplicationForReasonAndReportWithDescription");
    if (bksKill) {
        bksKill(bid, 1, NO, @"background timeout");
        KYALog(@"[KYATimeout] BKS terminate requested for %@",bid); return YES;
    }
    // Fallback: FBSSystemService ObjC selector.
    id service=Obj(NSClassFromString(@"FBSSystemService"),@"sharedService");
    SEL sel=NSSelectorFromString(@"terminateApplication:forReason:andReport:withDescription:");
    NSMethodSignature *sig=[service methodSignatureForSelector:sel];
    if (sig && sig.numberOfArguments==6) {
        NSInvocation *inv=[NSInvocation invocationWithMethodSignature:sig];
        inv.target=service; inv.selector=sel;
        NSString *desc=@"background timeout";
        unsigned long code=1; BOOL reportCrash=NO;
        [inv setArgument:&bid atIndex:2]; [inv setArgument:&code atIndex:3];
        [inv setArgument:&reportCrash atIndex:4]; [inv setArgument:&desc atIndex:5];
        [inv invoke];
        KYALog(@"[KYATimeout] FBS terminate requested for %@",bid); return YES;
    }
    KYALog(@"[KYATimeout] no termination API available for %@",bid); return NO;
}
static void Arm(void) {
    StopTimer(); if (!enabled || !deadlines.count) return;
    double nearest=INFINITY;
    for (NSString *bid in deadlines.allKeys) {
        if (!Allowed(bid)) [deadlines removeObjectForKey:bid];
        else nearest=MIN(nearest,[deadlines[bid] doubleValue]);
    }
    if (!isfinite(nearest)) return;
    double delay=MAX(0.25,nearest-TimeNow()); NSUInteger token=generation;
    timer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    if (!timer) { Fault(); return; }
    dispatch_source_set_timer(timer,dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),DISPATCH_TIME_FOREVER,NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer,^{ @autoreleasepool { @try {
        if (token!=generation || !enabled) return;
        KYALog(@"[KYATimeout] timer fired, checking %lu deadline(s)",(unsigned long)deadlines.count);
        StopTimer(); double now=TimeNow(); NSUInteger requests=0;
        for (NSString *bid in deadlines.allKeys) {
            if ([deadlines[bid] doubleValue]>now) continue;
            if (requests>=2) { deadlines[bid]=@(now+5); continue; }
            requests++;
            (void)RequestTermination(bid);
            [deadlines removeObjectForKey:bid];
        }
        Arm();
    } @catch (__unused NSException *e) { Fault(); } } });
    dispatch_resume(timer);
}
static void Reload(void) {
    @try {
        StopTimer(); [deadlines removeAllObjects]; [scenes removeAllObjects];
        NSDictionary *p=[NSDictionary dictionaryWithContentsOfFile:Path];
        prefs=[p isKindOfClass:NSDictionary.class]?p:@{};
        id ev=prefs[@"Enabled"];
        BOOL wantOn = [ev respondsToSelector:@selector(boolValue)] ? [ev boolValue] : YES; // default ON
        enabled=supported && wantOn;
        KYALog(@"[KYATimeout] enabled=%d supported=%d (fresh timing baseline)",enabled,supported);
    } @catch (__unused NSException *e) { Fault(); }
}
static void Changed(CFNotificationCenterRef c,void *o,CFStringRef n,const void *obj,CFDictionaryRef info) {
    (void)c;(void)o;(void)n;(void)obj;(void)info;
    dispatch_async(dispatch_get_main_queue(),^{ Reload(); });
}
static void NoteScene(id scene,id settings) {
    if (!enabled) return;
    @try {
        NSString *bid=Obj(Obj(scene,@"clientProcess"),@"bundleIdentifier");
        NSString *key=Obj(scene,@"identifier");
        if (Protected(bid) || ![key isKindOfClass:NSString.class]) return;
        if (scenes.count>=512 && ![scenes objectForKey:key]) return;
        [scenes setObject:scene forKey:key];
        BOOL valid=NO; BOOL background=Bool(settings,@"isBackgrounded",&valid);
        if (!valid) return;
        if (!background) [deadlines removeObjectForKey:bid];
        else if (Allowed(bid) && !deadlines[bid] && deadlines.count<256) {
            BOOL certain=NO;
            if (!HasForeground(bid,&certain) && certain) {
                deadlines[bid]=@(TimeNow()+KYADuration(bid));
                KYALog(@"[KYATimeout] deadline set for %@ at +%.0fs",bid,KYADuration(bid));
            }
        }
        Arm();
    } @catch (__unused NSException *e) { Fault(); }
}
static void (*originalApply)(id,SEL,id,id,id);
static void HookApply(id self,SEL cmd,id settings,id context,id completion) {
    originalApply(self,cmd,settings,context,completion);
    // Serialize all state and SpringBoard access on the main queue.
    __weak id weakScene=self;
    dispatch_async(dispatch_get_main_queue(),^{ if (enabled) NoteScene(weakScene,settings); });
}
__attribute__((constructor)) static void Load(void) {
    // No Objective-C here: injection filter already restricts us to SpringBoard.
    dispatch_async(dispatch_get_main_queue(),^{ @autoreleasepool { @try {
        NSOperatingSystemVersion v=NSProcessInfo.processInfo.operatingSystemVersion;
        if (v.majorVersion!=15) return;
        deadlines=[NSMutableDictionary new]; scenes=[NSMapTable strongToWeakObjectsMapTable];
        dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices",RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard",RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices",RTLD_LAZY);
        Class cls=NSClassFromString(@"FBScene");
        typedef void (*Hook)(Class,SEL,IMP,IMP *);
        Hook hook=(Hook)dlsym(RTLD_DEFAULT,"MSHookMessageEx");
        if (!hook) hook=(Hook)dlsym(RTLD_DEFAULT,"_MSHookMessageEx");
        KYALog(@"[KYATimeout] diag cls=%p hook=%p",(__bridge void*)cls,(void*)hook);
        SEL sel=NSSelectorFromString(@"_applyMutableSettings:withTransitionContext:completion:");
        if (cls && hook && sel) {
            Method m=class_getInstanceMethod(cls,sel);
            KYALog(@"[KYATimeout] diag sel=%s method=%p argc=%d",sel_getName(sel),(void*)m,m?method_getNumberOfArguments(m):-1);
            if (m && method_getNumberOfArguments(m)==5) {
                hook(cls,sel,(IMP)HookApply,(IMP *)&originalApply);
                supported=originalApply!=NULL;
            }
        }
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),NULL,Changed,CFSTR("com.king.killyourapps/ReloadPrefs"),NULL,CFNotificationSuspensionBehaviorDeliverImmediately);
        Reload();
        KYALog(@"[KYATimeout] loaded sceneHook=%d",supported);
    } @catch (__unused NSException *e) { Fault(); } } });
}
