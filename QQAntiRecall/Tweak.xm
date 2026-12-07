#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>

/*
 QQAntiRecall — QQ (NTQQ 9.x) 数据层防撤回
 ============================================================
 原理：撤回是"事后修饰"指令——原始消息早已落到本地。只要在数据层把
 撤回通知的处理函数吞掉（收到撤回包直接 return），消息就原样保留。
 hook 在 QQ 进程内，进程存活期间前后台都会触发，与 UI 是否渲染无关。
 这正是微信 WCPulse 数据层防撤回能在后台生效的原因。

 两条路径：
 1) 经典已知 hook 点（%hook QQMessageRecallModule）：有据可查、最安全，
    命中老版本与仍保留该类的版本。
 2) 动态保守扫描：遍历已加载类，仅当【方法返回 void】且【方法名精确匹配
    撤回通知处理入口形态】时才 hook，作为 9.x 改名的兜底。绝不碰有返回值
    的方法，避免读到垃圾返回值导致崩溃；绝不碰系统类。

 开关与日志：
   偏好域 com.king.qqantirecall（plist 在 /var/mobile/Library/Preferences/）
   - enabled：总开关，默认 YES
   - dynamicScan：动态兜底扫描，默认 YES
   日志：~/Documents/qq_antirecall.log （QQ 沙盒内可写）

 限制（务必知悉）：
 1. 消息到达时若已被服务端先撤、或进程挂起期间补拉，本地从未有原文，救不回。
 2. iOS 进程被 jetsam/suspend 时任何 hook 都不会执行；需 QQ 保持存活。
 3. 修改客户端行为有账号风控风险，仅供自有设备学习研究。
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
        NSString *d1 = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        path = [d1 stringByAppendingPathComponent:@"qq_antirecall.log"];
    });
    return path;
}
static void QARLog(NSString *fmt, ...) {
    va_list args; va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"[QQAR %@] %@\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle], msg];
    @try {
        NSString *p = QARLogPath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:p]) [fm createFileAtPath:p contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
    } @catch (NSException *e) { }
    NSLog(@"[QQAntiRecall] %@", msg);
}

#pragma mark - 动态保守扫描

static NSMutableSet *QARHooked = nil;

// 系统/无关类前缀，直接跳过，避免误伤
static BOOL QARSkipClass(NSString *cls) {
    static NSArray *prefixes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"NS", @"UI", @"_UI", @"_NS", @"CA", @"CF", @"AV", @"AVC", @"CM",
                     @"MTL", @"GL", @"OS_", @"Swift", @"WebKit", @"WK", @"PK", @"QL",
                     @"PH", @"CN", @"NE", @"NW", @"Home", @"SFSafari", @"UIView", @"CALayer"];
    });
    for (NSString *p in prefixes) if ([cls hasPrefix:p]) return YES;
    return NO;
}

// 精确判断是否"撤回通知处理入口"。要求同时满足：
//  (a) 语义含 recall/revoke/withdraw
//  (b) 是接收/处理/通知形态，不是"发起撤回"
//  (c) 由调用方另行确认返回类型为 void
static BOOL QARIsRecallEntry(SEL sel) {
    if (!sel) return NO;
    NSString *m = NSStringFromSelector(sel);
    NSString *low = [m lowercaseString];
    BOOL hasRecall = [low rangeOfString:@"recall"].location != NSNotFound ||
                     [low rangeOfString:@"revoke"].location != NSNotFound ||
                     [low rangeOfString:@"withdraw"].location != NSNotFound;
    if (!hasRecall) return NO;
    // 发起撤回的动作 → 绝不能拦（否则用户自己撤不回）
    NSArray *exclude = @[@"send", @"request", @"doRevoke", @"doRecall", @"click", @"tap", @"begin", @"commit"];
    for (NSString *e in exclude) if ([low rangeOfString:[e lowercaseString]].location != NSNotFound) return NO;
    // 接收/处理/通知形态
    NSArray *entry = @[@"recv", @"handle", @"notify", @"onre", @"process", @"solve", @"didreceive", @"receive"];
    for (NSString *e in entry) if ([low rangeOfString:[e lowercaseString]].location != NSNotFound) return YES;
    return NO;
}

static void QARHookClassIfNeeded(Class cls) {
    const char *cn = class_getName(cls);
    if (!cn) return;
    NSString *clsName = [NSString stringWithUTF8String:cn];
    if (QARSkipClass(clsName)) return;
    // 类名无撤回相关的跳过（大幅缩小范围，降到最保守）
    NSString *cl = [clsName lowercaseString];
    BOOL clsRelevant = [cl rangeOfString:@"recall"].location != NSNotFound ||
                       [cl rangeOfString:@"revoke"].location != NSNotFound ||
                       [cl rangeOfString:@"msg"].location != NSNotFound ||
                       [cl rangeOfString:@"message"].location != NSNotFound ||
                       [cl rangeOfString:@"chat"].location != NSNotFound;
    if (!clsRelevant) return;

    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        Method mth = list[i];
        SEL sel = method_getName(mth);
        if (!QARIsRecallEntry(sel)) continue;
        // 只 hook 返回 void 的方法（避免有返回值方法读到垃圾）
        char *ret = method_copyReturnType(mth);
        BOOL isVoid = (ret && ret[0] == 'v');
        free(ret);
        if (!isVoid) continue;
        NSString *key = [NSString stringWithFormat:@"%@|%@", clsName, NSStringFromSelector(sel)];
        if ([QARHooked containsObject:key]) continue;
        [QARHooked addObject:key];
        IMP blockIMP = imp_implementationWithBlock(^void(id _self, ...) { });
        IMP old = class_replaceMethod(cls, sel, blockIMP, method_getTypeEncoding(mth));
        if (old) QARLog(@"DYNAMIC-HOOK %@ %@", clsName, NSStringFromSelector(sel));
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

#pragma mark - 经典已知 hook 点

// 老版本 / 保留该类的版本：C2C、群、讨论组撤回通知，直接吞掉
%hook QQMessageRecallModule
- (void)recvC2CRecallNotify:(const void *)buf bufferLen:(int)len subcmd:(int)subcmd isOnline:(BOOL)online voipNotifyInfo:(id)info {
    QARLog(@"BLOCK recvC2CRecallNotify (好友撤回)");
}
- (void)recvGroupRecallNotify:(char *)buf bufferLen:(unsigned int)len isOnline:(BOOL)online voipNotifyInfo:(id)info {
    QARLog(@"BLOCK recvGroupRecallNotify (群撤回)");
}
- (void)recvDiscussRecallNotify:(char *)buf bufferLen:(unsigned int)len isOnline:(BOOL)online voipNotifyInfo:(id)info {
    QARLog(@"BLOCK recvDiscussRecallNotify (讨论组撤回)");
}
- (void)handleRecallNotify:(id)model isOnline:(BOOL)online {
    QARLog(@"BLOCK handleRecallNotify");
}
%end

%ctor {
    QARHooked = [NSMutableSet new];
    BOOL on = QAREnabled();
    int pid = getpid();
    QARLog(@"BOOT QQAntiRecall enabled=%@ dynamicScan=%@ pid=%d", on ? @"YES" : @"NO", QARDynamicScan() ? @"YES" : @"NO", pid);
    if (!on) return;
    if (QARDynamicScan()) {
        QARScanAllClasses();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (QAREnabled() && QARDynamicScan()) QARScanAllClasses();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (QAREnabled() && QARDynamicScan()) QARScanAllClasses();
        });
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            if (QAREnabled() && QARDynamicScan()) QARScanAllClasses();
        }];
    }
    %init;
}
