#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/*
 QQAntiRecall v4.1 - precise probe, crash-fixed.

 v4 crashed at launch: log stopped right after "NOTIFY-HOOK total=2" and never
 reached "CELL-HOOK" / "PROBE-START". Root cause = QARHookCells() (the v3
 leftover that batch-hooks EVERY table/collection cell method at constructor
 time). v4.1 DISABLES cell hooking entirely and only does:
   1) notification bus hook (log recall notice name, no risky KVC harvest)
   2) dump recall methods on the correct classes (read-only, cannot crash)
   3) forwarding hooks ONLY on a strict whitelist of high-value selectors
      (no getters/setters) -> EXACT-HIT log
   4) swallow the recall gray-tip insert
 This build must not crash. If it still does, the log will show the exact
 last line reached.

 ---- original v4 header below ----
 QQAntiRecall v4 - precise probe on the CORRECT recall classes (route A).

 Why v1 failed: empty IMP on downstream UI handlers, never hit.
 Why v2 failed: hooks installed but ZERO HOOK-HIT. The NTAIOChat handlers are
   edge-screen UI branches, not the recall path.
 Why v3 inconclusive: notification bus + cell cache, but no confirmation of
   which recall method actually fires.

 v4 strategy (static analysis of QQ 9.2.70 binary already done):
   1) Discover the real recall classes found in the binary:
      QQMessageRecallModule / QQMessageRecallNetEngine /
      QQMessageRecallPackageHandler / FARecallMgr / OCIKernelMsgService /
      OCMsgRecallInfo / FARecallC2C / FARecallDiscuss.
   2) Dump every method whose selector contains recall/revoke, with its IMP
      and type encoding. This tells us the exact runtime surface.
   3) Install SAFE forwarding hooks on those methods (original IMP always
      called, arguments never inspected) -> EXACT-HIT log proves which one
      fires on recall. No float/struct-arg methods are hooked.
   4) Swallow the gray-tip insert method (insertRecallGrayTips2AioIfneed)
      which only shows the "message recalled" hint - low risk, may help.
   5) Keep v3 notification bus (notice name) + cell text cache restore as a
      foreground fallback so this build is useful even before the next pass.

 Version guard: only installs exact hooks on 9.2.70 (dump still runs on any
   version). SAFE: no arg dereference, original IMP always called except the
   deliberate gray-tip swallow. No substrate/jbroot/ellekit dependency.
 Log:   ~/Documents/qq_antirecall.log
 Pool:  ~/Documents/qq_antirecall_msgs.plist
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
    NSString *line = [NSString stringWithFormat:@"[QQAR4 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
    @try {
        NSString *path = QARLogPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { }
}

#pragma mark - persistent text pool

static NSString *QARPoolPath(void) {
    static dispatch_once_t once; static NSString *p = nil;
    dispatch_once(&once, ^{
        p = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/qq_antirecall_msgs.plist"];
    });
    return p;
}
static NSMutableArray *QARPool = nil;
static NSMutableSet *QARPoolSeen = nil;
static void QARPoolLoad(void) {
    NSArray *a = [NSArray arrayWithContentsOfFile:QARPoolPath()];
    QARPool = a ? [a mutableCopy] : [NSMutableArray array];
    QARPoolSeen = [NSMutableSet setWithArray:QARPool];
}
static void QARPoolSave(void) {
    @try { [QARPool writeToFile:QARPoolPath() atomically:YES]; } @catch (NSException *e) { }
}
static void QARPoolAdd(NSString *s) {
    if (s.length < 2 || s.length > 4000) return;
    if ([s hasPrefix:@"<"] && [s hasSuffix:@">"]) return;
    if ([QARPoolSeen containsObject:s]) return;
    [QARPoolSeen addObject:s];
    [QARPool addObject:s];
    if (QARPool.count > 2000) {
        NSArray *drop = [QARPool subarrayWithRange:NSMakeRange(0, 200)];
        [QARPoolSeen minusSet:[NSSet setWithArray:drop]];
        [QARPool removeObjectsInRange:NSMakeRange(0, 200)];
    }
    QARPoolSave();
}

#pragma mark - per-indexPath cell cache (restore source)

static NSMutableDictionary *QARCellCache = nil;

static BOOL QARIsRecallHint(NSString *s) {
    if (!s) return NO;
    NSString *l = [s lowercaseString];
    if ([s rangeOfString:@"撤回"].location != NSNotFound) return YES;
    if ([l rangeOfString:@"recall"].location != NSNotFound) return YES;
    if ([l rangeOfString:@"revoke"].location != NSNotFound) return YES;
    return NO;
}
static BOOL QARIsNoise(NSString *s) {
    if (!s || s.length < 2) return YES;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    if ([[s stringByTrimmingCharactersInSet:digits] length] == 0) return YES;
    if ([[s stringByTrimmingCharactersInSet:alnum] length] == 0 && s.length < 6) return YES;
    return NO;
}

#pragma mark - view text helpers

static NSString *QARTextOfView(UIView *v) {
    if (!v) return nil;
    @try {
        if ([v isKindOfClass:[UILabel class]]) return ((UILabel *)v).text;
        if ([v isKindOfClass:[UITextView class]]) return ((UITextView *)v).text;
        if ([v isKindOfClass:[UITextField class]]) return ((UITextField *)v).text;
    } @catch (NSException *e) { }
    return nil;
}
static void QARSetTextOfView(UIView *v, NSString *t) {
    @try {
        if ([v isKindOfClass:[UILabel class]]) ((UILabel *)v).text = t;
        else if ([v isKindOfClass:[UITextView class]]) ((UITextView *)v).text = t;
        else if ([v isKindOfClass:[UITextField class]]) ((UITextField *)v).text = t;
    } @catch (NSException *e) { }
}
static void QARFindLongest(UIView *v, UIView **best, NSUInteger *bestLen, int depth) {
    if (!v || depth > 8) return;
    NSString *t = QARTextOfView(v);
    if (t.length > *bestLen) { *bestLen = t.length; *best = v; }
    for (UIView *sub in v.subviews) QARFindLongest(sub, best, bestLen, depth + 1);
}
static UIView *QARLongestTextLabel(UIView *v) {
    UIView *best = nil; NSUInteger len = 0;
    QARFindLongest(v, &best, &len, 0);
    return best;
}

static void QARProcessCell(id cell, NSIndexPath *ip, NSString *vc) {
    if (!cell || ![cell isKindOfClass:[UIView class]] || !ip) return;
    UIView *view = (UIView *)cell;
    UIView *label = QARLongestTextLabel(view);
    NSString *text = QARTextOfView(label);
    if (!text || text.length < 1) return;
    NSString *key = [NSString stringWithFormat:@"%@|%ld|%ld", vc ?: @"?", (long)ip.section, (long)ip.row];
    if (QARIsRecallHint(text)) {
        NSString *orig = [QARCellCache objectForKey:key];
        if (orig.length && ![orig isEqualToString:text]) {
            QARSetTextOfView(label, orig);
            QARLog(@"RESTORE key=%@ orig=%@", key, [orig substringToIndex:MIN(orig.length, 200)]);
        } else {
            QARLog(@"RECALL-CELL key=%@ text=%@ (no cache)", key, [text substringToIndex:MIN(text.length, 120)]);
        }
    } else if (!QARIsNoise(text) && text.length <= 4000) {
        [QARCellCache setObject:text forKey:key];
        QARPoolAdd(text);
    }
}

#pragma mark - notification harvesting

static void QARHarvest(id obj, NSString *tag, int depth) {
    if (!obj || depth > 4) return;
    @try {
        if ([obj isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)obj;
            if (s.length >= 2 && s.length <= 4000) {
                QARLog(@"NTEXT %@ = %@", tag, [s substringToIndex:MIN(s.length, 300)]);
                QARPoolAdd(s);
            }
        } else if ([obj isKindOfClass:[NSDictionary class]]) {
            for (id k in (NSDictionary *)obj) {
                QARHarvest([(NSDictionary *)obj objectForKey:k], [NSString stringWithFormat:@"%@.%@", tag, k], depth + 1);
            }
        } else if ([obj isKindOfClass:[NSArray class]]) {
            int n = 0;
            for (id v in (NSArray *)obj) { if (n++ > 20) break; QARHarvest(v, [NSString stringWithFormat:@"%@[%d]", tag, n], depth + 1); }
        } else if ([obj isKindOfClass:[NSNotification class]]) {
            NSNotification *note = (NSNotification *)obj;
            QARLog(@"NOTE obj name=%@", note.name);
            QARHarvest(note.userInfo, [NSString stringWithFormat:@"%@.info", tag], depth + 1);
        }
        // v4.1: arbitrary-object KVC harvest REMOVED. Calling valueForKey: on
        // internal QQ model objects from inside a notification post hook was a
        // crash risk. Only NSString/NSDictionary/NSArray/NSNotification are
        // inspected now.
    } @catch (NSException *e) { }
}
static void QAROnNotificationName(NSString *name, id obj, NSDictionary *ui) {
    if (!name) return;
    NSString *l = [name lowercaseString];
    BOOL hit = [l rangeOfString:@"recall"].location != NSNotFound
            || [l rangeOfString:@"revoke"].location != NSNotFound
            || [name rangeOfString:@"撤回"].location != NSNotFound;
    if (!hit) return;
    QARLog(@"NOTIFY name=%@", name);
    QARHarvest(obj, @"obj", 0);
    QARHarvest(ui, @"info", 0);
}

static int QARNotifyHooks = 0;
static void QARHookNCName(id cls, SEL sel, NSString *tag) {
    if (!cls) return;
    Method m = class_getInstanceMethod((Class)cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (!orig) return;
    IMP newImp = imp_implementationWithBlock(^(__unused id self, NSString *name, id obj, NSDictionary *ui) {
        @autoreleasepool { @try { QAROnNotificationName(name, obj, ui); } @catch (NSException *e) { } }
        void (*fn)(id, SEL, id, id, id) = (void (*)(id, SEL, id, id, id))orig;
        fn(self, sel, name, obj, ui);
    });
    method_setImplementation(m, newImp);
    QARNotifyHooks++;
    QARLog(@"HOOKED NC|%@", tag);
}
static void QARHookNCOne(id cls, SEL sel, NSString *tag) {
    if (!cls) return;
    Method m = class_getInstanceMethod((Class)cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    if (!orig) return;
    IMP newImp = imp_implementationWithBlock(^(__unused id self, NSNotification *note) {
        @autoreleasepool { @try { QAROnNotificationName(note.name, note.object, note.userInfo); } @catch (NSException *e) { } }
        void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))orig;
        fn(self, sel, note);
    });
    method_setImplementation(m, newImp);
    QARNotifyHooks++;
    QARLog(@"HOOKED NC|%@", tag);
}
static void QARHookNotificationBus(void) {
    NSMutableSet *classes = [NSMutableSet set];
    Class c1 = [NSNotificationCenter class];
    if (c1) [classes addObject:(id)c1];
    Class c2 = objc_getClass("NSConcreteNotificationCenter");
    if (c2) [classes addObject:(id)c2];
    Class c3 = [NSNotificationCenter defaultCenter] ? object_getClass([NSNotificationCenter defaultCenter]) : Nil;
    if (c3) [classes addObject:(id)c3];
    for (id cls in classes) {
        QARHookNCName(cls, @selector(postNotificationName:object:userInfo:), @"postNotificationName:object:userInfo:");
        QARHookNCOne(cls, @selector(postNotification:), @"postNotification:");
    }
}

#pragma mark - cell hooks

static BOOL QARClassNameMatch(NSString *cn) {
    if (!cn) return NO;
    NSArray *kw = @[@"AIO", @"Chat", @"Msg", @"Message", @"Session", @"Buddy", @"Contact", @"QQ", @"NTAIO", @"Stream"];
    for (NSString *k in kw) {
        if ([cn rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}
static int QARCellHooks = 0;
static void QARHookCells(void) {
    SEL selW = @selector(tableView:willDisplayCell:forRowAtIndexPath:);
    SEL selC = @selector(tableView:cellForRowAtIndexPath:);
    SEL selWI = @selector(collectionView:willDisplayCell:forItemAtIndexPath:);
    SEL selCI = @selector(collectionView:cellForItemAtIndexPath:);
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class *)malloc(sizeof(Class) * (n + 1));
    objc_getClassList(buf, n);
    int matched = 0;
    for (int i = 0; i < n; i++) {
        Class cls = buf[i];
        NSString *cn = NSStringFromClass(cls) ?: @"";
        if (!QARClassNameMatch(cn)) continue;
        matched++;
        Method mw = class_getInstanceMethod(cls, selW);
        if (mw) {
            IMP orig = method_getImplementation(mw);
            IMP newImp = imp_implementationWithBlock(^(__unused id self, id tv, id cell, NSIndexPath *ip) {
                @autoreleasepool { QARProcessCell(cell, ip, NSStringFromClass([self class])); }
                void (*fn)(id, SEL, id, id, id) = (void (*)(id, SEL, id, id, id))orig;
                fn(self, selW, tv, cell, ip);
            });
            method_setImplementation(mw, newImp);
            QARCellHooks++;
        }
        Method mc = class_getInstanceMethod(cls, selC);
        if (mc) {
            IMP orig = method_getImplementation(mc);
            IMP newImp = imp_implementationWithBlock(^id(__unused id self, id tv, NSIndexPath *ip) {
                id (*fn)(id, SEL, id, id) = (id (*)(id, SEL, id, id))orig;
                id cell = fn(self, selC, tv, ip);
                @autoreleasepool { QARProcessCell(cell, ip, NSStringFromClass([self class])); }
                return cell;
            });
            method_setImplementation(mc, newImp);
            QARCellHooks++;
        }
        Method mwi = class_getInstanceMethod(cls, selWI);
        if (mwi) {
            IMP orig = method_getImplementation(mwi);
            IMP newImp = imp_implementationWithBlock(^(__unused id self, id cv, id cell, NSIndexPath *ip) {
                @autoreleasepool { QARProcessCell(cell, ip, NSStringFromClass([self class])); }
                void (*fn)(id, SEL, id, id, id) = (void (*)(id, SEL, id, id, id))orig;
                fn(self, selWI, cv, cell, ip);
            });
            method_setImplementation(mwi, newImp);
            QARCellHooks++;
        }
        Method mci = class_getInstanceMethod(cls, selCI);
        if (mci) {
            IMP orig = method_getImplementation(mci);
            IMP newImp = imp_implementationWithBlock(^id(__unused id self, id cv, NSIndexPath *ip) {
                id (*fn)(id, SEL, id, id) = (id (*)(id, SEL, id, id))orig;
                id cell = fn(self, selCI, cv, ip);
                @autoreleasepool { QARProcessCell(cell, ip, NSStringFromClass([self class])); }
                return cell;
            });
            method_setImplementation(mci, newImp);
            QARCellHooks++;
        }
    }
    free(buf);
    QARLog(@"CELL-HOOK classes=%d matched=%d hooks=%d", n, matched, QARCellHooks);
}

#pragma mark - precise recall-class probe (route A)

// Real recall classes located by static analysis of QQ 9.2.70 binary.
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

// v4.1 strict hook whitelist. Only action/handler methods are safe to forward
// with a void-returning IMP. Getters (isRecallNotify / recallMsgSeq ...) return
// a value; forwarding those with a void IMP corrupts the caller -> crash.
// These are strong recall-path candidates; everything else is dump-only.
static BOOL QARSelWorthHook(SEL sel) {
    if (!sel) return NO;
    NSString *s = NSStringFromSelector(sel) ?: @"";
    NSArray *hits = @[
        @"onRecvMsgRecallResult:",
        @"onFARecallResult:error:",
        @"onMsgRecall:",
        @"onRecvRecallMsg",
        @"onRecvC2CRecallMsg",
        @"onRecvGroupRecallMsg",
        @"receiveRecallNotification",
        @"onReceiveRecallMsgNotification",
        @"receiveRecallNotificationAt:",
        @"parseC2CRecallNotify",
        @"handleSideAccountRecallNotify",
        @"handleRecallNotify",
        @"recvC2CRecallNotify",
        @"deleteRecallMsg",
        @"deleteRecallMsgForLocal",
        @"recallMsg:msgIds:cb:",
        @"insertRecallGrayTips2AioIfneed:isGroup:",
    ];
    for (NSString *h in hits) {
        if ([s rangeOfString:h options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

// Return type must be void ('v') to forward safely with our void IMPs.
static BOOL QARReturnIsVoid(Method m) {
    char *rt = method_copyReturnType(m);
    if (!rt) return NO;
    BOOL isVoid = (rt[0] == 'v');
    free(rt);
    return isVoid;
}

// Strip quoted class names from a type encoding so we can test for real
// float/double/struct argument codes without false positives.
static BOOL QARHasRiskyArgTypes(const char *types) {
    if (!types) return NO;
    NSMutableString *clean = [NSMutableString string];
    BOOL inQuote = NO;
    for (const char *p = types; *p; p++) {
        char c = *p;
        if (c == '"') { inQuote = !inQuote; continue; }
        if (!inQuote) [clean appendFormat:@"%c", c];
    }
    const char *t = [clean UTF8String];
    // digits are offsets; skip them. Flag f/d (float/double), { ( struct.
    for (const char *p = t; *p; p++) {
        char c = *p;
        if (c >= '0' && c <= '9') continue;
        if (c == 'f' || c == 'd' || c == '{' || c == '(' || c == 'b') return YES;
    }
    return NO;
}

// Track hooked (class,selector) pairs so repeated passes never double-hook.
static NSMutableSet *QARHookedPairs = nil;
static NSString *QARPairKey(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls) ?: @"?", NSStringFromSelector(sel) ?: @"?"];
}

// Forwarding hooks, one per argument count. Arguments are NEVER dereferenced;
// we only log the method identity. Original IMP is always called.
// Each helper keeps a fixed number of id-typed args. The class name inside the
// block is resolved dynamically from self (a captured autoreleased NSString
// would dangle after the install-time autorelease pool drains).
static IMP QARForward0(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL))orig)(self, sel);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=0", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward1(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id))orig)(self, sel, a);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=1", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward2(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id, id))orig)(self, sel, a, b);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=2", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward3(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b, id c) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id, id, id))orig)(self, sel, a, b, c);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=3", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward4(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b, id c, id d) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id, id, id, id))orig)(self, sel, a, b, c, d);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=4", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward5(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b, id c, id d, id e) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id, id, id, id, id))orig)(self, sel, a, b, c, d, e);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=5", cn, NSStringFromSelector(sel));
    return nimp;
}
static IMP QARForward6(Class cls, SEL sel, NSString *cn) {
    Method m = class_getInstanceMethod(cls, sel); if (!m) return NULL;
    IMP orig = method_getImplementation(m); if (!orig) return NULL;
    NSString *pair = QARPairKey(cls, sel); if ([QARHookedPairs containsObject:pair]) return NULL;
    [QARHookedPairs addObject:pair];
    IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b, id c, id d, id e, id f) {
        QARLog(@"EXACT-HIT %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel));
        ((void (*)(id, SEL, id, id, id, id, id, id))orig)(self, sel, a, b, c, d, e, f);
    });
    method_setImplementation(m, nimp);
    QARLog(@"EXACT-HOOK %@ %@ n=6", cn, NSStringFromSelector(sel));
    return nimp;
}

static int QARExactHooks = 0;
static int QARDumpedMethods = 0;

// Dump all recall-related methods for a class; install forwarding hooks.
static void QARProbeClass(Class cls, NSString *cn, BOOL installHooks) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return;
    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel = method_getName(m);
        if (!QARSelIsRecall(sel)) continue;
        IMP imp = method_getImplementation(m);
        const char *types = method_getTypeEncoding(m);
        unsigned int nargs = method_getNumberOfArguments(m);
        int extra = (int)nargs - 2;
        BOOL risky = QARHasRiskyArgTypes(types);
        QARDumpedMethods++;
        BOOL retVoid = QARReturnIsVoid(m);
        BOOL worth = QARSelWorthHook(sel);
        QARLog(@"METHOD %@ %@ imp=%p n=%d risky=%d void=%d worth=%d types=%@", cn,
                NSStringFromSelector(sel), (void *)imp, extra, risky ? 1 : 0,
                retVoid ? 1 : 0, worth ? 1 : 0,
                types ? [NSString stringWithUTF8String:types] : @"-");
        // v4.1: three safety gates before installing any hook.
        if (!installHooks || risky || !retVoid || !worth || extra < 0 || extra > 6) continue;
        IMP applied = NULL;
        switch (extra) {
            case 0: applied = QARForward0(cls, sel, cn); break;
            case 1: applied = QARForward1(cls, sel, cn); break;
            case 2: applied = QARForward2(cls, sel, cn); break;
            case 3: applied = QARForward3(cls, sel, cn); break;
            case 4: applied = QARForward4(cls, sel, cn); break;
            case 5: applied = QARForward5(cls, sel, cn); break;
            case 6: applied = QARForward6(cls, sel, cn); break;
        }
        if (applied) QARExactHooks++;
    }
    free(methods);
}

// Also find classes at runtime whose NAME contains Recall (catches ones the
// static list missed), then probe them.
static void QARProbeAllRecallClasses(BOOL installHooks) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class *)malloc(sizeof(Class) * (n + 1));
    objc_getClassList(buf, n);
    for (int i = 0; i < n; i++) {
        Class cls = buf[i];
        NSString *cn = NSStringFromClass(cls) ?: @"";
        NSString *l = [cn lowercaseString];
        if ([l rangeOfString:@"recall"].location == NSNotFound) continue;
        QARLog(@"DYNAMIC-CLASS %@", cn);
        QARProbeClass(cls, cn, installHooks);
    }
    free(buf);
}

// Swallow the gray-tip insert only. It just renders the "message recalled"
// hint; dropping it is low risk and may immediately hide the recall notice.
static int QARSwallowHooks = 0;
static void QARSwallowGrayTip(void) {
    SEL sel = @selector(insertRecallGrayTips2AioIfneed:isGroup:);
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class *)malloc(sizeof(Class) * (n + 1));
    objc_getClassList(buf, n);
    for (int i = 0; i < n; i++) {
        Class cls = buf[i];
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) continue;
        unsigned int nargs = method_getNumberOfArguments(m);
        if (nargs - 2 != 2) continue;
        if (!QARReturnIsVoid(m)) continue;
        NSString *pair = QARPairKey(cls, sel);
        if ([QARHookedPairs containsObject:pair]) continue;
        [QARHookedPairs addObject:pair];
        IMP nimp = imp_implementationWithBlock(^(__unused id self, id a, id b) {
            QARLog(@"SWALLOW gray-tip %@", NSStringFromClass([self class]));
        });
        method_setImplementation(m, nimp);
        QARSwallowHooks++;
        QARLog(@"SWALLOW-HOOK %@", NSStringFromClass(cls));
    }
    free(buf);
}

static void QARProbeRecallClasses(void) {
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?";
    BOOL isTarget = [ver isEqualToString:@"9.2.70"];
    QARLog(@"PROBE-START ver=%@ target=%d", ver, isTarget ? 1 : 0);
    // Swallow the gray-tip FIRST so its pair is reserved; the probe dump below
    // will still log it but will not install a forwarding hook on the same SEL.
    if (isTarget) QARSwallowGrayTip();
    for (NSString *name in QARRecallClassNames()) {
        Class cls = objc_getClass([name UTF8String]);
        if (!cls) { QARLog(@"CLASS-MISS %@", name); continue; }
        QARLog(@"CLASS-FOUND %@", name);
        QARProbeClass(cls, name, isTarget);
    }
    QARProbeAllRecallClasses(isTarget);
    QARLog(@"PROBE-DONE dumped=%d hooks=%d swallow=%d", QARDumpedMethods, QARExactHooks, QARSwallowHooks);
}

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARPoolLoad();
        QARCellCache = [NSMutableDictionary dictionary];
        QARHookedPairs = [NSMutableSet set];
        QARLog(@"BOOT QQAntiRecall v4.1 precise-probe pool=%lu", (unsigned long)QARPool.count);
        // v4.1: QARHookCells() DISABLED (crash root cause at constructor time).
        QARHookNotificationBus();
        QARLog(@"NOTIFY-HOOK total=%d", QARNotifyHooks);
        QARLog(@"PROBE-BEGIN");
        QARProbeRecallClasses();
        QARLog(@"PROBE-INIT-DONE");
        // A second pass after 3s catches lazily-registered classes. Cell hooks
        // are NOT reinstalled here (they are the crash source).
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool {
                QARLog(@"PROBE-2ND-PASS");
                QARProbeRecallClasses();
            }
        });
    }
}
