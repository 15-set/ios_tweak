#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/*
 QQAntiRecall v2 - probe and cache build (injection, self-contained).

 Why v1 failed: hooking the recall NOTIFICATION handlers seen in the device
 log (FARecallMgr, NTAIOChat handlers) and returning empty did not stop recall.
 The real recall is executed in NTQQ native C++ kernel; those handlers only
 refresh UI. Native layer is unreachable from pure Objective-C runtime.

 v2 goal (probe + cache), SAFE:
  - Hook the exact classes/selectors observed in the real device log.
  - Do NOT swallow them: call the original IMP so QQ behaves 100% normally.
  - Reflect over the argument object and dump its real structure/values ONCE
    per class, so we can learn what data a recall notification actually carries.
  - Harvest any readable message text into a local cache plist. This is the
    raw material for a later "restore original message" build.

 No crash risk: BOOL setters are excluded; all reflection is guarded.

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
    NSString *line = [NSString stringWithFormat:@"[QQAR2 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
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
        if (s) [names addObject:NSStringFromSelector(s)];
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
    [QAROrig setObject:[NSValue valueWithPointer:orig] forKey:key];

    NSValue *origVal = [NSValue valueWithPointer:orig];
    NSString *capturedKey = [key copy];
    NSString *capturedSel = [selName copy];
    IMP newImp = imp_implementationWithBlock(^(__unused id self, id arg1) {
        @autoreleasepool {
            if (!QARBusy) {
                QARLog(@"HOOK-HIT %@", capturedKey);
                QARInspect(arg1, capturedSel, 0);
            }
        }
        // Always call the original implementation: QQ behavior stays normal.
        IMP o = [origVal pointerValue];
        void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))o;
        fn(self, sel, arg1);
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
    NSString *pairs[][2] = {
        { "FARecallMgr", "onRecvMsgRecallResult:" },
        { "NTAIOChat.NTAIOMultiSelectToHereHandlerBuilder", "onReceiveRecallMsgNotification:" },
        { "NTAIOChat.NTAIOEGPetHandlerBuilder", "receiveRecallNotification:" },
        { "NTAIOChat.NTAIOReplyMsgHandlerBuilder", "receiveRecallNotificationAt:" },
        { "NTAIOChat.NTStreamMsgAIOHandler", "receiveRecallNotification:" },
        { "NTAIOChat.NTAIOFloatEarManager", "onRecvRecallMsg:" },
        { "MultForwardAIOChat.NTAIOMultForwardViewController", "receiveRecallNotification:" }
    };
    for (int i = 0; i < (int)(sizeof(pairs)/sizeof(pairs[0])); i++) {
        NSString *cn = [NSString stringWithUTF8String:pairs[i][0]];
        NSString *sn = [NSString stringWithUTF8String:pairs[i][1]];
        Class cls = QARResolveClass(cn);
        if (cls) {
            QARDumpClassMethods(cls);
            QARHookOne(cls, sn);
        } else {
            QARLog(@"CLASS-NOT-REGISTERED %@", cn);
        }
    }
    // OCMsgRecallInfo is the recall model; dump its structure for later restore.
    Class info = QARResolveClass(@"OCMsgRecallInfo");
    if (info) QARDumpClassMethods(info);
}

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARDumpedInstances = [NSMutableSet set];
        QARDumpedClasses = [NSMutableSet set];
        QAROrig = [NSMutableDictionary dictionary];
        QARLog(@"BOOT QQAntiRecall v2 probe+cache");
        QARLog(@"CACHE loaded %lu items", (unsigned long)QARCacheLoad().count);
        QARInstallObserved();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARInstallObserved(); }
        });
    }
}
