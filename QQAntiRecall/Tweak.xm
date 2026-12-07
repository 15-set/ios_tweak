#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <string.h>

/*
 QQAntiRecall v5.0.0 - precise interception with REAL signatures from the v4.3 device dump.

 WHY v4.3 worked: it used the v2 stable framework (7 fixed hooks, exact one-id
 signatures, original IMP always called) + READ-ONLY dump. No crash loop.

 The v4.3 log gave us the TRUE method signatures. Key discovery:
   The real recall entrypoints are Objective-C methods (they have full OC type
   encodings), NOT opaque native C++ functions. So we can intercept them with
   the ObjC runtime - no inline hook / ElleKit needed, works foreground+background.

 v5 STRATEGY (safety first - the user already suffered 3 crash loops):
   1. FLAG LOCK (core): force OCMsgRecallInfo setIsRecallNotify: / setIsTracelessRecall:
      to NO. Signature v20@0:8B16 = void(self, BOOL). Verified in device dump.
      At runtime we CHECK the encoding before hooking. Call original with NO.
   2. PACKET SWALLOW (C2C): hook QQMessageRecallNetEngine
      parseC2CRecallNotify:bufferLen:subcmd:model: (B40@0:8r^v16i24i28^{RecallModel=}32
      = BOOL(const void*, int, int, void*)). Return YES without applying recall.
      We never dereference any pointer arg. Signature checked (return type 'B').
   3. SIDE-ACCOUNT PROBE: hook QQMessageRecallModule
      handleSideAccountRecallNotify:... as a PROBE that calls the original IMP
      (exact 5-arg signature) and logs a HIT, so we learn if group/side path fires.
   4. KEEP all 7 v2 fixed hooks + all read-only dumps (the proven-stable base).

 SAFETY:
   - Every new hook verifies the runtime type encoding before installing.
   - Version fingerprint: interception only on QQ 9.2.70; other versions dump only.
   - No objc_getClassList hooking. No fixed-signature blocks on unknown methods.
   - Scalar/pointer args are forwarded verbatim; no dereference.

 Log:   ~/Documents/qq_antirecall.log
 Cache: ~/Documents/qq_antirecall_msgs.plist
*/

#pragma mark - logging

static NSString *QARLogPath(void) {
    static dispatch_once_t once; static NSString *p = nil;
    dispatch_once(&once, ^{
        p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/qq_antirecall.log"];
    });
    return p;
}
static void QARLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setDateFormat:@"MM-dd HH:mm:ss"];
    NSString *line = [NSString stringWithFormat:@"[QQAR5 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
    @try {
        NSString *path = QARLogPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { }
}

#pragma mark - cache

static NSString *QARCachePath(void) {
    static dispatch_once_t once; static NSString *p = nil;
    dispatch_once(&once, ^{
        p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/qq_antirecall_msgs.plist"];
    });
    return p;
}
static NSMutableArray *QARCacheLoad(void) {
    NSMutableArray *a = [NSMutableArray arrayWithContentsOfFile:QARCachePath()];
    return a ?: [NSMutableArray array];
}
static void QARCacheAppend(NSString *text) {
    if (text.length < 2 || text.length > 4000) return;
    @try {
        NSMutableArray *a = QARCacheLoad();
        if ([a containsObject:text]) return;
        [a addObject:text];
        if (a.count > 500) [a removeObjectsInRange:NSMakeRange(0, a.count - 500)];
        [a writeToFile:QARCachePath() atomically:YES];
    } @catch (NSException *e) { }
}

#pragma mark - reflection probe

static BOOL QARBusy = NO;
static NSMutableSet *QARDumpedInstances = nil;
static NSMutableSet *QARDumpedClasses = nil;
static int QARMaxProps = 80;

static void QARInspect(id obj, NSString *tag, int depth) {
    if (!obj || depth > 3 || QARBusy) return;
    QARBusy = YES;
    @try {
        Class cls = [obj class];
        NSString *cn = NSStringFromClass(cls) ?: @"?";

        if (QARDumpedInstances && ![QARDumpedInstances containsObject:cn]) {
            [QARDumpedInstances addObject:cn];
            NSMutableArray *names = [NSMutableArray array];
            unsigned int pc = 0;
            objc_property_t *props = class_copyPropertyList(cls, &pc);
            for (unsigned int i = 0; i < pc && i < QARMaxProps; i++) {
                const char *pn = property_getName(props[i]);
                if (pn) [names addObject:[NSString stringWithUTF8String:pn]];
            }
            free(props);
            QARLog(@"STRUCT %@ class=%@ props(%u)=%@", tag, cn, pc, [names componentsJoinedByString:@","]);
        }

        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)obj;
            for (id k in dict) {
                id v = [dict objectForKey:k];
                QARBusy = NO;
                QARInspect(v, [NSString stringWithFormat:@"%@.%@", tag, k], depth + 1);
                QARBusy = YES;
            }
        } else if ([obj isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)obj;
            int n = 0;
            for (id v in arr) {
                if (n++ > 15) break;
                QARBusy = NO;
                QARInspect(v, [NSString stringWithFormat:@"%@[%d]", tag, n], depth + 1);
                QARBusy = YES;
            }
        } else if ([obj isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)obj;
            if (s.length >= 2 && s.length <= 3000) {
                if (![s hasPrefix:@"<"] || ![s hasSuffix:@">"]) {
                    QARLog(@"TEXT %@ = %@", tag, s.length > 300 ? [s substringToIndex:300] : s);
                    QARCacheAppend(s);
                }
            }
        } else if ([obj isKindOfClass:[NSNumber class]]) {
            if (depth <= 2) QARLog(@"NUM %@ = %@", tag, obj);
        } else if ([obj isKindOfClass:[NSNotification class]]) {
            NSNotification *nt = (NSNotification *)obj;
            QARLog(@"NOTIFY %@ name=%@", tag, nt.name);
            QARBusy = NO;
            QARInspect(nt.userInfo, [NSString stringWithFormat:@"%@.info", tag], depth + 1);
            QARBusy = YES;
        } else {
            unsigned int pc = 0;
            objc_property_t *props = class_copyPropertyList(cls, &pc);
            for (unsigned int i = 0; i < pc && i < QARMaxProps; i++) {
                const char *pn = property_getName(props[i]);
                if (!pn) continue;
                NSString *key = [NSString stringWithUTF8String:pn];
                id val = nil;
                @try { val = [obj valueForKey:key]; } @catch (NSException *e) { continue; }
                if (!val) continue;
                if ([val isKindOfClass:[NSString class]] || [val isKindOfClass:[NSNumber class]]
                    || [val isKindOfClass:[NSDictionary class]] || [val isKindOfClass:[NSArray class]]) {
                    QARBusy = NO;
                    QARInspect(val, [NSString stringWithFormat:@"%@.%@", tag, key], depth + 1);
                    QARBusy = YES;
                }
            }
            free(props);
        }
    } @catch (NSException *e) {
        QARLog(@"INSPECT-ERR %@ %@", tag, [e reason] ?: @"?");
    }
    QARBusy = NO;
}

// Dump the method list of a class once (class-level, no instance needed).
static void QARDumpClassMethods(Class cls) {
    if (!cls) return;
    NSString *cn = NSStringFromClass(cls) ?: @"?";
    if (QARDumpedClasses && [QARDumpedClasses containsObject:cn]) return;
    [QARDumpedClasses addObject:cn];
    NSMutableArray *names = [NSMutableArray array];
    unsigned int mc = 0;
    Method *ms = class_copyMethodList(cls, &mc);
    for (unsigned int i = 0; i < mc && i < 120; i++) {
        SEL s = method_getName(ms[i]);
        if (!s) continue;
        NSString *sn = NSStringFromSelector(s) ?: @"?";
        [names addObject:sn];
        NSString *low = [sn lowercaseString];
        if ([low rangeOfString:@"recall"].location != NSNotFound
            || [low rangeOfString:@"revoke"].location != NSNotFound) {
            const char *ty = method_getTypeEncoding(ms[i]);
            unsigned int na = method_getNumberOfArguments(ms[i]);
            IMP imp = method_getImplementation(ms[i]);
            QARLog(@"SIG %@ %@ n=%u imp=%p types=%@", cn, sn,
                   (na >= 2) ? (na - 2) : 0, (void *)imp,
                   ty ? [NSString stringWithUTF8String:ty] : @"-");
        }
    }
    free(ms);
    QARLog(@"CLASSMETHODS %@ count=%u methods=%@", cn, mc, [names componentsJoinedByString:@","]);
}

#pragma mark - v2 stable safe hooks (call original, unchanged)

static NSMutableDictionary *QAROrig = nil;

static void QARHookOne(Class cls, NSString *selName) {
    if (!cls) return;
    SEL sel = sel_registerName([selName UTF8String]);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), selName];
    if ([QAROrig objectForKey:key]) return;
    IMP orig = method_getImplementation(m);
    if (!orig) return;
    void *origPtr = (void *)orig;
    [QAROrig setObject:[NSValue valueWithPointer:origPtr] forKey:key];

    NSValue *origVal = [NSValue valueWithPointer:origPtr];
    NSString *capturedKey = [key copy];
    NSString *capturedSel = [selName copy];
    SEL capturedSelRef = sel;
    IMP newImp = imp_implementationWithBlock(^(__unused id self, id arg1) {
        @autoreleasepool {
            if (!QARBusy) {
                QARLog(@"HOOK-HIT %@", capturedKey);
                QARInspect(arg1, capturedSel, 0);
            }
        }
        IMP o = (IMP)[origVal pointerValue];
        void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))o;
        fn(self, capturedSelRef, arg1);
    });
    method_setImplementation(m, newImp);
    QARLog(@"HOOKED %@", key);
}

static Class QARResolveClass(NSString *name) {
    Class c = objc_getClass([name UTF8String]);
    if (c) return c;
    NSArray *parts = [name componentsSeparatedByString:@"."];
    if (parts.count > 1) return objc_getClass([[parts lastObject] UTF8String]);
    return Nil;
}

static void QARInstallObserved(void) {
    // Exact classes/selectors from the real device log (v2 proven stable).
    NSArray *pairs = @[
        @[ @"FARecallMgr", @"onRecvMsgRecallResult:" ],
        @[ @"NTAIOChat.NTAIOMultiSelectToHereHandlerBuilder", @"onReceiveRecallMsgNotification:" ],
        @[ @"NTAIOChat.NTAIOEGPetHandlerBuilder", @"receiveRecallNotification:" ],
        @[ @"NTAIOChat.NTAIOReplyMsgHandlerBuilder", @"receiveRecallNotificationAt:" ],
        @[ @"NTAIOChat.NTStreamMsgAIOHandler", @"receiveRecallNotification:" ],
        @[ @"NTAIOChat.NTAIOFloatEarManager", @"onRecvRecallMsg:" ],
        @[ @"MultForwardAIOChat.NTAIOMultForwardViewController", @"receiveRecallNotification:" ]
    ];
    for (NSArray *pair in pairs) {
        NSString *cn = pair[0];
        NSString *sn = pair[1];
        Class cls = QARResolveClass(cn);
        if (cls) {
            QARDumpClassMethods(cls);
            QARHookOne(cls, sn);
        } else {
            QARLog(@"CLASS-NOT-REGISTERED %@", cn);
        }
    }
    // READ-ONLY dumps of the recall classes found by static analysis.
    NSArray *dumpOnly = @[
        @"QQMessageRecallModule", @"QQMessageRecallNetEngine", @"QQMessageRecallPackageHandler",
        @"FARecallMgr", @"FARecallC2C", @"FARecallDiscuss", @"OCIKernelMsgService",
        @"OCMsgRecallInfo", @"IQQMessageRecallModuleService", @"NTAIOChatRecallService",
    ];
    for (NSString *cn in dumpOnly) {
        Class c = QARResolveClass(cn);
        if (c) QARDumpClassMethods(c);
        else QARLog(@"CLASS-MISS %@", cn);
    }
}

#pragma mark - v5 precise interception (verified signatures)

static NSMutableSet *QARV5Installed = nil;
static int QARFlagHits = 0;
static int QARSwallowHits = 0;
static int QARSideHits = 0;

static BOOL QARIsTargetVersion(void) {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    QARLog(@"VER-CHECK %@ (target 9.2.70)", ver);
    return [ver isEqualToString:@"9.2.70"];
}

// void (self, BOOL): encoding must be v..@0:8B16 (v20@0:8B16 in 9.2.70 dump).
static BOOL QARSigIsVoidBool(id cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    const char *ty = method_getTypeEncoding(m);
    if (!ty) return NO;
    return ty[0] == 'v' && strstr(ty, "@0:8B16") != NULL;
}

// (1) FLAG LOCK: force the recall flag to NO. void(self,BOOL), verified.
static void QARHookFlagLock(Class cls, NSString *selName) {
    if (!cls) return;
    SEL sel = sel_registerName([selName UTF8String]);
    if (!QARSigIsVoidBool(cls, sel)) {
        QARLog(@"SKIP-FLAG sig-mismatch %@ %@", NSStringFromClass(cls), selName);
        return;
    }
    Method m = class_getInstanceMethod(cls, sel);
    IMP orig = method_getImplementation(m);
    if (!orig) return;
    NSString *key = [NSString stringWithFormat:@"FLAG|%@|%@", NSStringFromClass(cls), selName];
    if ([QARV5Installed containsObject:key]) return;
    [QARV5Installed addObject:key];

    NSString *capKey = [key copy];
    SEL capSel = sel;
    IMP newImp = imp_implementationWithBlock(^(__unused id self, BOOL flag) {
        QARFlagHits++;
        if (flag) QARLog(@"FLAG-OFF %@ req=1 forced=0 total=%d", capKey, QARFlagHits);
        void (*fn)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))orig;
        fn(self, capSel, NO);   // force the recall flag OFF
    });
    method_setImplementation(m, newImp);
    QARLog(@"HOOK-FLAG %@", key);
}

// (2) PACKET SWALLOW: C2C recall parser returns BOOL; swallow it (pretend OK).
//     B40@0:8r^v16i24i28^{RecallModel=}32 = BOOL(const void*, int, int, void*).
static void QARHookParseC2C(Class cls) {
    if (!cls) return;
    SEL sel = sel_registerName("parseC2CRecallNotify:bufferLen:subcmd:model:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    const char *ty = method_getTypeEncoding(m);
    if (!ty || ty[0] != 'B') {   // must return BOOL
        QARLog(@"SKIP-PARSE sig-mismatch ty=%s", ty ? ty : "-");
        return;
    }
    NSString *key = @"SWALLOW|QQMessageRecallNetEngine|parseC2CRecallNotify";
    if ([QARV5Installed containsObject:key]) return;
    [QARV5Installed addObject:key];

    IMP newImp = imp_implementationWithBlock(^BOOL(__unused id self, const void *buf, int len, int subcmd, void *model) {
        QARSwallowHits++;
        QARLog(@"SWALLOW-C2C len=%d subcmd=%d total=%d", len, subcmd, QARSwallowHits);
        // Do NOT call original, do NOT dereference buf/model. Pretend parse succeeded.
        return YES;
    });
    method_setImplementation(m, newImp);
    QARLog(@"HOOK-SWALLOW parseC2CRecallNotify");
}

// (3) SIDE-ACCOUNT PROBE: exact 5-arg signature, call original. Learn if it fires.
//     @48@0:8r^v16i24i28Q32^B40 = id(const void*, int, int, unsigned long long, BOOL*).
static void QARHookSideAccount(Class cls) {
    if (!cls) return;
    SEL sel = sel_registerName("handleSideAccountRecallNotify:bufferLen:subcmd:bindUin:tracelessFlag:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    const char *ty = method_getTypeEncoding(m);
    if (!ty || ty[0] != '@') {
        QARLog(@"SKIP-SIDE sig-mismatch ty=%s", ty ? ty : "-");
        return;
    }
    NSString *key = @"SIDE|QQMessageRecallModule|handleSideAccountRecallNotify";
    if ([QARV5Installed containsObject:key]) return;
    [QARV5Installed addObject:key];

    IMP orig = method_getImplementation(m);
    if (!orig) return;
    SEL capSel = sel;
    IMP newImp = imp_implementationWithBlock(^id(__unused id self, const void *buf, int len, int subcmd, unsigned long long bindUin, BOOL *flag) {
        QARSideHits++;
        QARLog(@"SIDE-HIT len=%d subcmd=%d bind=%llu total=%d", len, subcmd, bindUin, QARSideHits);
        id (*fn)(id, SEL, const void *, int, int, unsigned long long, BOOL *) =
            (id (*)(id, SEL, const void *, int, int, unsigned long long, BOOL *))orig;
        return fn(self, capSel, buf, len, subcmd, bindUin, flag);
    });
    method_setImplementation(m, newImp);
    QARLog(@"HOOK-SIDE handleSideAccountRecallNotify (probe, call orig)");
}

static void QARInstallV5(void) {
    if (!QARIsTargetVersion()) {
        QARLog(@"V5-SKIP version != 9.2.70, interception disabled (dump only)");
        return;
    }
    QARLog(@"V5-INSTALL begin (version 9.2.70)");

    // (1) Flag lock on OCMsgRecallInfo.
    Class info = objc_getClass("OCMsgRecallInfo");
    if (info) {
        QARHookFlagLock(info, @"setIsRecallNotify:");
        QARHookFlagLock(info, @"setIsTracelessRecall:");
    } else {
        QARLog(@"V5-MISS OCMsgRecallInfo");
    }

    // (2) C2C packet swallow.
    Class net = objc_getClass("QQMessageRecallNetEngine");
    if (net) QARHookParseC2C(net);
    else QARLog(@"V5-MISS QQMessageRecallNetEngine");

    // (3) Side-account probe.
    Class mod = objc_getClass("QQMessageRecallModule");
    if (mod) QARHookSideAccount(mod);
    else QARLog(@"V5-MISS QQMessageRecallModule");

    QARLog(@"V5-INSTALL done flagHits=%d swallowHits=%d sideHits=%d", QARFlagHits, QARSwallowHits, QARSideHits);
}

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARDumpedInstances = [NSMutableSet set];
        QARDumpedClasses = [NSMutableSet set];
        QAROrig = [NSMutableDictionary dictionary];
        QARV5Installed = [NSMutableSet set];
        QARLog(@"BOOT QQAntiRecall v5.0.0 precise-intercept");
        QARLog(@"CACHE loaded %lu items", (unsigned long)QARCacheLoad().count);
        QARInstallObserved();      // v2 stable 7 hooks + dumps (verified not to crash)
        QARLog(@"INSTALL-DONE (constructor safe point)");
        QARInstallV5();            // v5 precise interception (after stable base)
        QARLog(@"V5-PHASE-DONE");
        // Deferred re-install for lazily registered classes (v4.3 proved safe).
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); QARInstallV5(); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); QARInstallV5(); }
        });
    }
}
