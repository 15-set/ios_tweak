#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/*
 QQAntiRecall v4.2 - READ-ONLY diagnostic probe. CRASH-FIX PRIORITY.

 History:
   v2   : opened fine, but anti-recall never worked (hooked wrong classes).
   v4   : crash. Log stopped after "NOTIFY-HOOK total=2" (before CELL-HOOK).
          Root cause candidate: QARHookCells() batch-hooking table/collection
          cell methods at constructor time.
   v4.1 : disabled QARHookCells, but STILL crash. Log now stops after
          "PROBE-START" -> the crash is inside the probe itself: the gray-tip
          SWALLOW (method_setImplementation) and/or forwarding hooks and/or
          notification-center hook. All of these MUTATE QQ at launch.

 v4.2 : REMOVE EVERYTHING THAT MUTATES QQ. This build ONLY does read-only
        Objective-C runtime introspection (objc_getClass / class_copyMethodList
        / method_getTypeEncoding) and writes the class/method list to the log.
        No method_setImplementation anywhere. No notification hook. No swallow.
        This is essentially what v2 safely did (v2 opened fine while dumping
        the exact same kind of method list), so this build MUST open.

        Every step is log-guarded so if it still crashes we know the exact line.

 Log: ~/Documents/qq_antirecall.log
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
    NSString *line = [NSString stringWithFormat:@"[QQAR42 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
    @try {
        NSString *path = QARLogPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { }
}

#pragma mark - read-only class/method dump

static NSArray *QARRecallClassNames(void) {
    return @[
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
}

static BOOL QARSelIsRecall(SEL sel) {
    if (!sel) return NO;
    NSString *s = NSStringFromSelector(sel) ?: @"";
    NSString *l = [s lowercaseString];
    return [l rangeOfString:@"recall"].location != NSNotFound
        || [l rangeOfString:@"revoke"].location != NSNotFound
        || [s rangeOfString:@"撤回"].location != NSNotFound;
}

// Read-only: enumerate a class's methods, log every recall-related one.
// No mutation of any kind.
static void QARDumpClass(Class cls, NSString *cn) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) { QARLog(@"DUMP %@ no-methods", cn); return; }
    int shown = 0;
    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel = method_getName(m);
        if (!QARSelIsRecall(sel)) continue;
        IMP imp = method_getImplementation(m);
        const char *types = method_getTypeEncoding(m);
        unsigned int nargs = method_getNumberOfArguments(m);
        shown++;
        QARLog(@"METHOD %@ %@ imp=%p n=%u types=%@", cn,
                NSStringFromSelector(sel), (void *)imp, (nargs >= 2) ? (nargs - 2) : 0,
                types ? [NSString stringWithUTF8String:types] : @"-");
    }
    free(methods);
    QARLog(@"DUMP %@ total=%u recall=%d", cn, count, shown);
}

static void QARRunDiagnostic(void) {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    QARLog(@"DIAG-START ver=%@", ver);

    QARLog(@"STEP-1 static classes begin");
    for (NSString *name in QARRecallClassNames()) {
        Class cls = objc_getClass([name UTF8String]);
        if (!cls) { QARLog(@"CLASS-MISS %@", name); continue; }
        QARLog(@"CLASS-FOUND %@", name);
        QARDumpClass(cls, name);
    }
    QARLog(@"STEP-2 static classes done");

    QARLog(@"STEP-3 dynamic scan begin");
    int n = objc_getClassList(NULL, 0);
    QARLog(@"STEP-3a classList count=%d", n);
    if (n > 0) {
        Class *buf = (Class *)malloc(sizeof(Class) * (n + 1));
        objc_getClassList(buf, n);
        int dynFound = 0;
        for (int i = 0; i < n; i++) {
            Class cls = buf[i];
            NSString *cn = NSStringFromClass(cls) ?: @"";
            NSString *l = [cn lowercaseString];
            if ([l rangeOfString:@"recall"].location == NSNotFound) continue;
            dynFound++;
            QARLog(@"DYNAMIC-CLASS %@", cn);
            QARDumpClass(cls, cn);
        }
        free(buf);
        QARLog(@"STEP-3b dynamic found=%d", dynFound);
    }
    QARLog(@"STEP-4 all done");
}

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARLog(@"BOOT QQAntiRecall v4.2 read-only (no hooks, no swallows)");
        QARRunDiagnostic();
        QARLog(@"BOOT-DONE (constructor returned safely)");
    }
}
