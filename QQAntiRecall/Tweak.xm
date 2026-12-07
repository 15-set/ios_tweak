#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>

/*
 QQAntiRecall - QQ (NTQQ 9.x) anti-recall, self-contained injection build.

 Zero external deps: no libsubstrate/ellekit. Uses pure Objective-C runtime.
 install name is @rpath, inject into QQ.ipa directly.

 Idea: recall is an after-the-fact修饰 command; original messages are already
 local. Swallow the recall notification handler (return immediately) and the
 message stays. Hook runs inside QQ process, so it works in background too.

 Implementation: class_getInstanceMethod + method_setImplementation -> empty IMP.
   1) Known classic hooks on QQMessageRecallModule recv/handle recall methods.
   2) Conservative runtime scan: only void-returning, recall-notification-entry
      methods on relevant classes are replaced. Never touch system classes.

 Prefs domain com.king.qqantirecall in /var/mobile/Library/Preferences/
   enabled: master switch, default YES
   dynamicScan: runtime scan, default YES
 Log: ~/Documents/qq_antirecall.log

 Limits:
 1. If a message was already recalled server-side before arrival, nothing to keep.
 2. If the process is suspended/jetsammed, no in-process hook can run.
 3. Modifying client behavior has account risk; for personal study only.
*/

static NSDictionary *QARPrefs(void) {
    static NSDictionary *cache = nil;
    static NSDate *last = nil;
    NSDate *now = [NSDate date];
    if (!cache || !last || [now timeIntervalSinceDate:last] > 5.0) {
        NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:
            @"/var/mobile/Library/Preferences/com.king.qqantirecall.plist"];
        cache = p ?: @{};
        last = now;
    }
    return cache;
}
static BOOL QAREnabled(void) {
    id v = [QARPrefs() objectForKey:@"enabled"];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES;
}
static BOOL QARDynamicScan(void) {
    id v = [QARPrefs() objectForKey:@"dynamicScan"];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : YES;
}

static NSString *QARLogPath(void) {
    static dispatch_once_t once; static NSString *path = nil;
    dispatch_once(&once, ^{
        path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/qq_antirecall.log"];
    });
    return path;
}
static void QARLog(NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setDateFormat:@"MM-dd HH:mm:ss"];
    NSString *line = [NSString stringWithFormat:@"[QQAR %@] %@\n", [df stringFromDate:[NSDate date]], msg];
    @try {
        NSString *p = QARLogPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:p]) [fm createFileAtPath:p contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { }
    NSLog(@"[QQAntiRecall] %@", msg);
}

#pragma mark - 空 IMP（吞掉撤回）

static void QAREmptyIMP(void) {
    /* intentionally empty */
}

#pragma mark - 保守动态扫描

static NSMutableSet *QARHooked = nil;

static BOOL QARSkipClass(NSString *cls) {
    static NSArray *prefixes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"NS", @"UI", @"_UI", @"_NS", @"CA", @"CF", @"AV", @"AVC", @"CM",
                     @"MTL", @"GL", @"OS_", @"Swift", @"WebKit", @"WK", @"PK", @"QL",
                     @"PH", @"CN", @"NE", @"NW", @"SFSafari", @"CALayer"];
    });
    for (NSString *p in prefixes) if ([cls hasPrefix:p]) return YES;
    return NO;
}

static BOOL QARIsRecallEntry(SEL sel) {
    if (!sel) return NO;
    NSString *m = NSStringFromSelector(sel);
    NSString *low = [m lowercaseString];
    BOOL hasRecall = [low rangeOfString:@"recall"].location != NSNotFound ||
                     [low rangeOfString:@"revoke"].location != NSNotFound ||
                     [low rangeOfString:@"withdraw"].location != NSNotFound;
    if (!hasRecall) return NO;
    NSArray *exclude = @[@"send", @"request", @"dorevoke", @"dorecall", @"click", @"tap", @"begin", @"commit"];
    for (NSString *e in exclude) if ([low rangeOfString:e].location != NSNotFound) return NO;
    NSArray *entry = @[@"recv", @"handle", @"notify", @"onre", @"process", @"solve", @"didreceive", @"receive"];
    for (NSString *e in entry) if ([low rangeOfString:e].location != NSNotFound) return YES;
    return NO;
}

static void QARSwizzle(Class cls, SEL sel, const char *cn) {
    Method mth = class_getInstanceMethod(cls, sel);
    if (!mth) return;
    char *ret = method_copyReturnType(mth);
    BOOL isVoid = (ret && ret[0] == 'v');
    free(ret);
    if (!isVoid) return;  // 只吞 void 方法
    NSString *key = [NSString stringWithFormat:@"%s|%@", cn, NSStringFromSelector(sel)];
    if ([QARHooked containsObject:key]) return;
    IMP old = method_setImplementation(mth, (IMP)QAREmptyIMP);
    if (old && old != (IMP)QAREmptyIMP) {
        [QARHooked addObject:key];
        QARLog(@"DYNAMIC-HOOK %s %@", cn, NSStringFromSelector(sel));
    }
}

static void QARHookClassIfNeeded(Class cls) {
    const char *cn = class_getName(cls);
    if (!cn) return;
    NSString *clsName = [NSString stringWithUTF8String:cn];
    if (QARSkipClass(clsName)) return;
    NSString *cl = [clsName lowercaseString];
    BOOL relevant = [cl rangeOfString:@"recall"].location != NSNotFound ||
                    [cl rangeOfString:@"revoke"].location != NSNotFound ||
                    [cl rangeOfString:@"msg"].location != NSNotFound ||
                    [cl rangeOfString:@"message"].location != NSNotFound ||
                    [cl rangeOfString:@"chat"].location != NSNotFound;
    if (!relevant) return;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(list[i]);
        if (QARIsRecallEntry(sel)) QARSwizzle(cls, sel, cn);
    }
    free(list);
}

static void QARScanAllClasses(void) {
    int num = objc_getClassList(NULL, 0);
    if (num <= 0) return;
    Class *classes = (Class *)calloc((size_t)num, sizeof(Class));
    objc_getClassList(classes, num);
    for (int i = 0; i < num; i++) QARHookClassIfNeeded(classes[i]);
    free(classes);
}

#pragma mark - 经典 hook 点（纯 runtime 实现，零 substrate）

static void QARInstallClassic(void) {
    const char *clsNames[] = {
        "QQMessageRecallModule",
        "MessageRevokeMgr",
        "QQRecallModule",
        "RecallC2CBaseProcessor"
    };
    const char *sels[] = {
        "recvC2CRecallNotify:bufferLen:subcmd:isOnline:voipNotifyInfo:",
        "recvGroupRecallNotify:bufferLen:isOnline:voipNotifyInfo:",
        "recvDiscussRecallNotify:bufferLen:isOnline:voipNotifyInfo:",
        "handleRecallNotify:isOnline:",
        "handleRecallNotify:isOnline:voipNotifyInfo:",
        "onRevokeMsg:",
        "onRevokeMsg:MsgWrap:ResultCode:ResultMsg:EducationMsg:",
        "solveRecallNotify:isOnline:voipNotifyInfo:",
        "recvRecallNotify:",
        "handleRecall:"
    };
    int hooked = 0;
    for (int c = 0; c < (int)(sizeof(clsNames)/sizeof(clsNames[0])); c++) {
        Class cls = objc_getClass(clsNames[c]);   // 不存在返回 Nil，安全
        if (!cls) continue;
        for (int s = 0; s < (int)(sizeof(sels)/sizeof(sels[0])); s++) {
            SEL sel = sel_registerName(sels[s]);
            Method mth = class_getInstanceMethod(cls, sel);
            if (!mth) continue;
            char *ret = method_copyReturnType(mth);
            BOOL isVoid = (ret && ret[0] == 'v');
            free(ret);
            if (!isVoid) continue;
            NSString *key = [NSString stringWithFormat:@"%s|%@", clsNames[c], sels[s] ? [NSString stringWithUTF8String:sels[s]] : @""];
            if ([QARHooked containsObject:key]) continue;
            IMP old = method_setImplementation(mth, (IMP)QAREmptyIMP);
            if (old && old != (IMP)QAREmptyIMP) {
                [QARHooked addObject:key];
                QARLog(@"CLASSIC-HOOK %s %s", clsNames[c], sels[s]);
                hooked++;
            }
        }
    }
    QARLog(@"经典 hook 命中 %d 个方法", hooked);
}

__attribute__((constructor)) static void QARInit(void) {
    @autoreleasepool {
        QARHooked = [NSMutableSet new];
        BOOL on = QAREnabled();
        QARLog(@"BOOT QQAntiRecall enabled=%@ dynamicScan=%@ pid=%d", on ? @"YES" : @"NO", QARDynamicScan() ? @"YES" : @"NO", getpid());
        if (!on) return;
        QARInstallClassic();
        if (QARDynamicScan()) {
            QARScanAllClasses();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @autoreleasepool { if (QAREnabled() && QARDynamicScan()) QARScanAllClasses(); }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @autoreleasepool { if (QAREnabled() && QARDynamicScan()) QARScanAllClasses(); }
            });
            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                @autoreleasepool { if (QAREnabled() && QARDynamicScan()) QARScanAllClasses(); }
            }];
        }
    }
}
