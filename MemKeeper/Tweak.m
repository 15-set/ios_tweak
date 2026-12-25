/*
 * MemKeeper — SpringBoard 插件
 *
 * 职责（全部以 mobile 身份在 SpringBoard 内运行，不依赖守护进程读文件）：
 *   1. 读取偏好域 com.15set.memkeeper 的设置。
 *   2. 枚举正在运行的 App 进程，把被保护 App 的 pid 连同样例配置写进
 *      「配置快照」文件（多个候选目录，尽量让 root 守护进程能读到）。
 *   3. 定时刷新「已安装 App 列表」，供设置界面的 App 选择页显示。
 *   4. 收到偏好变更 / 刷新 App 列表 / 注销 通知时立即响应。
 *
 * 真正的 jetsam 调整由 root 守护进程 memkeeperd 完成（见 daemon/）。
 */
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dispatch/dispatch.h>
#import <notify.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <signal.h>
#import <sys/sysctl.h>
#import <sys/stat.h>

static NSString * const kMKDomain = @"com.15set.memkeeper";
static NSString * const kMKVersion = @"0.1.0";
static NSString * const kMKCfgName = @"com.15set.memkeeper.cfg.plist";
static NSString * const kMKTweakLogName = @"com.15set.memkeeper.tweak.log";

static dispatch_queue_t sQueue = NULL;
static dispatch_source_t sTimer = NULL;
static NSMutableDictionary<NSString *, NSString *> *sBundleCache = nil;  /* app 路径 -> bundle id */
static NSString *sLastSummary = @"";
static NSTimeInterval sLastAppRefresh = 0;
static BOOL sStarted = NO;

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

static NSArray<NSString *> *MKDirs(void) {
    return @[@"/var/mobile/Library/Preferences",
             @"/var/tmp",
             @"/var/jb/var/tmp",
             @"/var/jb/tmp"];
}

static id MKReadPref(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kMKDomain);
    if (!value) return nil;
    id result = [(__bridge id)value copy];
    CFRelease(value);
    return result;
}

static BOOL MKBoolPref(NSString *key, BOOL fallback) {
    id v = MKReadPref(key);
    if (!v) return fallback;
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    return fallback;
}

static int MKIntPref(NSString *key, int fallback) {
    id v = MKReadPref(key);
    if ([v isKindOfClass:[NSNumber class]]) return [v intValue];
    return fallback;
}

static NSArray *MKArrayPref(NSString *key) {
    id v = MKReadPref(key);
    return [v isKindOfClass:[NSArray class]] ? v : @[];
}

static void MKWritePref(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kMKDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kMKDomain);
}

static void MKTweakLog(NSString *line) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *entry = [NSString stringWithFormat:@"%@ %@", [fmt stringFromDate:[NSDate date]], line];

    NSString *path = [@"/var/mobile/Library/Preferences" stringByAppendingPathComponent:kMKTweakLogName];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (old.length) {
        for (NSString *l in [old componentsSeparatedByString:@"\n"]) {
            if (l.length) [lines addObject:l];
        }
    }
    [lines addObject:entry];
    while (lines.count > 60) [lines removeObjectAtIndex:0];
    NSString *text = [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

/* ------------------------------------------------------------------ */
#pragma mark - process / bundle mapping

static NSArray<NSNumber *> *MKAllPids(void) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return @[];
    void *buf = malloc(size);
    if (!buf) return @[];
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    if (sysctl(mib, 4, buf, &size, NULL, 0) == 0) {
        size_t count = size / sizeof(struct kinfo_proc);
        struct kinfo_proc *procs = (struct kinfo_proc *)buf;
        for (size_t i = 0; i < count; i++) {
            [out addObject:@(procs[i].kp_proc.p_pid)];
        }
    }
    free(buf);
    return out;
}

static NSString *MKBundleForPid(pid_t pid) {
    char pathBuff[4096];
    if (proc_pidpath(pid, pathBuff, sizeof(pathBuff)) <= 0) return nil;
    NSString *execPath = [NSString stringWithUTF8String:pathBuff];
    if (!execPath.length) return nil;
    NSRange r = [execPath rangeOfString:@".app/"];
    if (r.location == NSNotFound) return nil;
    NSString *bundlePath = [execPath substringToIndex:r.location + 4];
    if (!([bundlePath hasPrefix:@"/private/var/containers/Bundle/Application/"] ||
          [bundlePath hasPrefix:@"/var/containers/Bundle/Application/"] ||
          [bundlePath hasPrefix:@"/Applications/"] ||
          [bundlePath hasPrefix:@"/var/jb/Applications/"])) {
        return nil;
    }
    NSString *cached = sBundleCache[bundlePath];
    if (cached) return cached.length ? cached : nil;
    NSString *bid = [NSBundle bundleWithPath:bundlePath].bundleIdentifier;
    if (!bid.length) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                              [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
        bid = info[@"CFBundleIdentifier"];
    }
    if (![bid isKindOfClass:[NSString class]]) bid = @"";
    sBundleCache[bundlePath] = bid;
    return bid.length ? bid : nil;
}

/* ------------------------------------------------------------------ */
#pragma mark - installed app list (for the settings UI)

static id MKSend(id obj, NSString *selectorName) {
    if (!obj) return nil;
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL MKBoolSend(id obj, NSString *selectorName) {
    if (!obj) return NO;
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static int MKIntSend(id obj, NSString *selectorName) {
    if (!obj) return 0;
    SEL sel = sel_registerName(selectorName.UTF8String);
    if (![obj respondsToSelector:sel]) return 0;
    return ((int (*)(id, SEL))objc_msgSend)(obj, sel);
}

static void MKRefreshInstalledApps(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MKRefreshInstalledApps();
        });
        return;
    }
    @autoreleasepool {
        Class controllerClass = objc_getClass("SBApplicationController");
        id controller = MKSend((id)controllerClass, @"sharedInstance");
        id appsObj = MKSend(controller, @"allApplications");
        NSMutableArray *list = [NSMutableArray array];
        if ([appsObj isKindOfClass:[NSArray class]]) {
            for (id app in (NSArray *)appsObj) {
                id bundleObj = MKSend(app, @"bundleIdentifier");
                if (![bundleObj isKindOfClass:[NSString class]] || ![bundleObj length]) continue;
                NSString *bundle = (NSString *)bundleObj;
                if ([bundle hasPrefix:@"com.apple."]) continue;
                NSString *name = MKSend(app, @"displayName");
                if (![name isKindOfClass:[NSString class]] || !name.length) name = bundle;
                [list addObject:@{ @"id": bundle, @"name": name }];
            }
        }
        [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];
        MKWritePref(@"installedApps", list);
        sLastAppRefresh = [NSDate date].timeIntervalSince1970;
    }
}

/* ------------------------------------------------------------------ */
#pragma mark - config snapshot

static NSDictionary *MKBuildSnapshot(void) {
    BOOL enabled = MKBoolPref(@"enabled", NO);
    BOOL allApps = MKBoolPref(@"allApps", NO);
    BOOL strong = MKBoolPref(@"strongBand", YES);
    int band = strong ? 9 : 8;
    int crit = MKIntPref(@"criticalPercent", 0);
    if (crit < 0) crit = 0;
    if (crit > 4) crit = 4;
    NSArray *protect = MKArrayPref(@"protectApps");

    NSMutableArray *targets = [NSMutableArray array];

    /* 首选：SpringBoard 自己的 SBApplicationController（bundle -> processState.pid），
       与系统认知完全一致；取不到时退回 /proc 扫描。 */
    BOOL usedSB = NO;
    Class controllerClass = objc_getClass("SBApplicationController");
    id controller = controllerClass ? MKSend((id)controllerClass, @"sharedInstance") : nil;
    id appsObj = MKSend(controller, @"allApplications");
    if ([appsObj isKindOfClass:[NSArray class]]) {
        usedSB = YES;
        for (id app in (NSArray *)appsObj) {
            id bundleObj = MKSend(app, @"bundleIdentifier");
            if (![bundleObj isKindOfClass:[NSString class]] || ![bundleObj length]) continue;
            NSString *bundle = (NSString *)bundleObj;
            if ([bundle hasPrefix:@"com.apple."]) continue;
            if (!allApps && ![protect containsObject:bundle]) continue;
            id state = MKSend(app, @"processState");
            if (!MKBoolSend(state, @"isRunning")) continue;
            int pid = MKIntSend(state, @"pid");
            if (pid <= 1) continue;
            [targets addObject:@{ @"pid": @(pid), @"bundle": bundle }];
        }
    }
    if (!usedSB) {
        for (NSNumber *pidNum in MKAllPids()) {
            pid_t pid = (pid_t)pidNum.intValue;
            NSString *bundle = MKBundleForPid(pid);
            if (!bundle.length) continue;
            if ([bundle hasPrefix:@"com.apple."]) continue;
            if (!allApps && ![protect containsObject:bundle]) continue;
            [targets addObject:@{ @"pid": pidNum, @"bundle": bundle }];
        }
    }

    return @{
        @"v": @1,
        @"ts": @([[NSDate date] timeIntervalSince1970]),
        @"enabled": @(enabled),
        @"allApps": @(allApps),
        @"band": @(band),
        @"criticalPercent": @(crit),
        @"pids": targets,
        @"tweakVersion": kMKVersion,
    };
}

static void MKPushSnapshot(void) {
    NSDictionary *snap = MKBuildSnapshot();
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:snap
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:NULL];
    if (!data) return;

    int okCount = 0;
    for (NSString *dir in MKDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:kMKCfgName];
        NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d", path, (int)getpid()];
        if ([data writeToFile:tmp options:NSDataWritingAtomic error:NULL]) {
            chmod(tmp.fileSystemRepresentation, 0644);
            if (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) okCount++;
        } else {
            unlink(tmp.fileSystemRepresentation);
        }
    }

    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *t in snap[@"pids"]) {
        if ([t[@"bundle"] isKindOfClass:[NSString class]]) [names addObject:t[@"bundle"]];
    }
    [names sortUsingSelector:@selector(compare:)];
    NSString *summary = [NSString stringWithFormat:@"enabled=%d all=%d band=%d crit=%d targets=%lu [%@] paths=%d",
                         [snap[@"enabled"] boolValue], [snap[@"allApps"] boolValue], [snap[@"band"] intValue],
                         [snap[@"criticalPercent"] intValue], (unsigned long)names.count,
                         [names componentsJoinedByString:@","], okCount];
    if (![summary isEqualToString:sLastSummary]) {
        sLastSummary = summary;
        MKTweakLog([NSString stringWithFormat:@"snapshot %@", summary]);
    }
}

/* ------------------------------------------------------------------ */
#pragma mark - lifecycle

static void MKStart(void) {
    if (sStarted) return;
    sStarted = YES;
    sBundleCache = [NSMutableDictionary dictionary];
    sQueue = dispatch_queue_create("com.15set.memkeeper.queue", DISPATCH_QUEUE_SERIAL);

    notify_register_dispatch("com.15set.memkeeper.changed", NULL, sQueue, ^(int token) {
        (void)token;
        MKPushSnapshot();
    });
    notify_register_dispatch("com.15set.memkeeper.refreshapps", NULL, sQueue, ^(int token) {
        (void)token;
        MKRefreshInstalledApps();
    });
    notify_register_dispatch("com.15set.memkeeper.respring", NULL, sQueue, ^(int token) {
        (void)token;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            kill(getpid(), SIGKILL);
        });
    });

    sTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sQueue);
    dispatch_source_set_timer(sTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 3 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(sTimer, ^{
        @autoreleasepool {
            MKPushSnapshot();
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - sLastAppRefresh > 60.0) MKRefreshInstalledApps();
        }
    });
    dispatch_resume(sTimer);

    MKTweakLog([NSString stringWithFormat:@"MemKeeper %@ loaded in SpringBoard", kMKVersion]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), sQueue, ^{
        MKRefreshInstalledApps();
        MKPushSnapshot();
    });
}

__attribute__((constructor))
static void MemKeeperInit(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            MKStart();
        });
    }
}
