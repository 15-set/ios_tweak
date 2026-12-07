#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

/*
 QQAntiRecall v3 - notification bus + cell text cache restore (self-contained injection).

 Why v1 failed: empty IMP on downstream UI handlers, never hit.
 Why v2 failed: hooks installed but ZERO HOOK-HIT during recall tests.
   The NTAIOChat handlers are edge-screen UI branches, not the recall path.

 v3 strategy (does NOT depend on catching the recall event itself):
   1) Hook NSNotificationCenter post methods. Every recall UI handler
      (receiveRecallNotification / onRecvRecallMsg) is driven by a notification,
      so the recall notice MUST pass through here. Dump name + userInfo, harvest
      every readable string into a persistent text pool.
   2) Hook table/collection view cell display methods on chat-like classes.
      Cache the longest text label per indexPath when a normal message renders;
      when a cell shows a recall hint ("...撤回..."), replace that label with the
      cached original text. This is the same approach LiteLoaderQQNT uses.

 SAFE: original IMP always called. No BOOL setter swallowing. All reflection guarded.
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
    NSString *line = [NSString stringWithFormat:@"[QQAR3 %@] %@\n", [df stringFromDate:[NSDate date]], msg];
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

#pragma mark - cell processing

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
        } else {
            unsigned int pc = 0;
            objc_property_t *ps = class_copyPropertyList([obj class], &pc);
            for (unsigned int i = 0; i < pc && i < 40; i++) {
                const char *pn = property_getName(ps[i]);
                if (!pn) continue;
                NSString *k = [NSString stringWithUTF8String:pn];
                id val = nil;
                @try { val = [obj valueForKey:k]; } @catch (NSException *e) { continue; }
                if ([val isKindOfClass:[NSString class]] || [val isKindOfClass:[NSDictionary class]] || [val isKindOfClass:[NSArray class]]) {
                    QARHarvest(val, [NSString stringWithFormat:@"%@.%@", tag, k], depth + 1);
                }
            }
            free(ps);
        }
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

#pragma mark - notification bus hooks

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

#pragma mark - init

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARPoolLoad();
        QARCellCache = [NSMutableDictionary dictionary];
        QARLog(@"BOOT QQAntiRecall v3 notify+cache pool=%lu", (unsigned long)QARPool.count);
        QARHookNotificationBus();
        QARLog(@"NOTIFY-HOOK total=%d", QARNotifyHooks);
        QARHookCells();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { QARHookCells(); QARHookNotificationBus(); }
        });
    }
}
