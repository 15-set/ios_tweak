#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/*
 QQAntiRecall v4.3 - v2 stable framework + extended READ-ONLY signature dump.

 WHY v4/v4.1 CRASHED (proven by comparing with the working v2 source):
   v2 (opens fine) hooks ONLY 7 fixed class+selector pairs, each with a fixed
   one-id-arg block signature, and NEVER calls objc_getClassList to hook.
   v4/v4.1 walked objc_getClassList and installed hooks with HARDCODED block
   signatures onto UNKNOWN methods. When a real method's argument/return types
   did not match the block (non-object args, BOOL, struct, non-void return),
   calling it corrupted registers/stack -> instant crash at constructor.

 v4.3 = EXACTLY the v2 safe code (same 7 hooks, same signatures, original IMP
   always called) + extended READ-ONLY dump of the recall classes found by
   static analysis, printing each method's FULL type encoding + arg count.
   NO objc_getClassList-based hooking. NO gray-tip swallow. NO notification
   hook. Nothing new is hooked, so this MUST open like v2 did.

   The dump gives us the true signatures so the next build can hook the real
   recall entry with the correct signature.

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
    NSString *line = [NSString stringWithFormat:@"[QQAR43 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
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
        // v4.3: full signature for recall-related methods (read-only).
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

#pragma mark - safe hooks (call original)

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
        // Always call the original implementation: QQ behavior stays normal.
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
    // Exact classes/selectors from the real device log. BOOL setters excluded.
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
    // v4.3: dump (READ-ONLY, never hook) the recall classes found by static
    // analysis of QQ 9.2.70. Full signatures are logged via SIG lines above.
    NSArray *dumpOnly = @[
        @"QQMessageRecallModule",
        @"QQMessageRecallNetEngine",
        @"QQMessageRecallPackageHandler",
        @"FARecallMgr",
        @"FARecallC2C",
        @"FARecallDiscuss",
        @"OCIKernelMsgService",
        @"OCMsgRecallInfo",
        @"IQQMessageRecallModuleService",
        @"NTAIOChatRecallService",
    ];
    for (NSString *cn in dumpOnly) {
        Class c = QARResolveClass(cn);
        if (c) QARDumpClassMethods(c);
        else QARLog(@"CLASS-MISS %@", cn);
    }
}

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARDumpedInstances = [NSMutableSet set];
        QARDumpedClasses = [NSMutableSet set];
        QAROrig = [NSMutableDictionary dictionary];
        QARLog(@"BOOT QQAntiRecall v4.3 v2stable+sigdump");
        QARLog(@"CACHE loaded %lu items", (unsigned long)QARCacheLoad().count);
        QARInstallObserved();
        QARLog(@"INSTALL-DONE (constructor safe point)");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); }
        });
    }
}
