// BatteryCycleEmbeddedSettings.xm v27 — 独立插件「手机亮屏」
//
// 作用：在「设置 → 电池 → 电池健康」下方插入一行纯文字入口「手机亮屏」，
// 点开后显示本轮亮屏/熄屏/合计。统计数据来自主插件「电池周期」写入的
// state.plist（本插件只读，不计时、不写、不覆盖主插件任何文件）。
//
// 机制（相对 v17 的根本改动）：
//  v17 失败原因：电池页 BatteryUIController 覆盖了 didSelect 且走系统 specifier 映射，
//    action 不被调用、detail push 一闪退回、insertContiguousSpecifiers 造成 indexPath 错位。
//  v18 做法：
//   1) hook 启动时就存在的 PSListController，viewDidLoad/viewWillAppear 里按类名抓到电池页；
//   2) 此时类已加载，用 objc runtime 动态替换 BatteryUIController 的 -specifiers 和
//      -tableView:didSelectRowAtIndexPath:，绕开「%ctor 时类未加载导致 hook 不注册」；
//   3) -specifiers 直接在返回数组里插行（数据源级），数组顺序与 cell 顺序天然一致；
//   4) 点击时按 cell 显示的文字判断，命中就手动 push 二级页并拦截系统默认处理，
//      不再依赖 indexPath→specifier 映射，彻底避免点到「电池健康」；
//   5) 插行前按 identifier 去重，杜绝重复入口。
//
// v20 修复（与原版「电池周期」同时安装时）：
//   a) 原版 v11 与本插件此前用同一个 identifier：BCT_EMBEDDED_BATTERY_CYCLE，
//      导致原版先插行后，本插件去重直接跳过 → 只看到原版那行且点不开。
//      现改用独立 identifier：BCT_EMBEDDED_BATTERY_CYCLE_V20，两行可同时存在。
//   b) 第一次进电池页不显示：安装 hook 后延迟强制 reloadSpecifiers/reloadData。
//   c) 点击识别改为优先按 specifier identifier，其次按 cell 文字，避免indexPath错位/文字为空。
//   d) 每次进入页面重新确认 didSelect 的 IMP 未被其他插件覆盖。
//
// v21 修复（BCTSettingsDebug-9.log：NEW SPECIFIERS inserted 但界面仍不显示）：
//   PSLinkCell 没有 action/detail 时会被 Preferences 视为无效链接行，specifiers 数组里有，
//   但表格不渲染。现给行补 action=bctOpenEmbedded: 并动态添加对应方法；
//   点击仍优先由 didSelect 拦截，action 只作为 PSLinkCell 的合法性与兜底。
//
// v22 修复（BCTSettingsDebug-10.log：ADD ACTION YES + 插入 + 强刷仍不显示）：
//   根因改为：直接修改 -specifiers 返回的数组不会影响 PSListController 内部缓存的
//   _specifiers，表格仍按旧缓存渲染。改回系统认可的 insertContiguousSpecifiers:atIndex:animated:
//   真正写入内部缓存并刷新表格；点击不再依赖映射，由 didSelect 按 specifier identifier 拦截。
//
// v23 修复（BCTSettingsDebug-11.log：INJECT V22 at 4 后FORCE RELOAD，仍不显示）：
//   BCTForceReloadOnce 调用的 reloadSpecifiers 会从原始 -specifiers 重建数组，把刚插入的行清掉。
//   现移除强制 reload；改为每次进入页面按当前 specifiers 实时判重，缺行就补插，不设永久标记。
//
// v24 修复（BCTSettingsDebug-12.log：行能显示但灰色不可点，第一遍不显示、多开几次才显示）：
//   a) PSLinkCell 缺少 enabled=YES / detail 会被当作禁用链接行渲染成灰色且不可点；
//      现补 enabled=YES、detail=BCTCycleTableController（告诉系统这是可 push 的链接行）。
//   b) 第一遍不显示是因为系统随后 reloadSpecifiers 从原始 plist 重建数组，把插入行清掉；
//      现 hook 电池页的 -reloadSpecifiers，在系统重建后延迟补插；
//      并在 -viewDidAppear: 也注入一次，保证首次进入即显示。
//   c) 若原版插件已注册同名 action，强制把该 selector 的实现覆盖为我们的实现，
//      确保点击兜底可用。
//
// v25 修复（BCTSettingsDebug-13.log：能点开但二级页空白，每点一次多一行）：
//   a) 日志 id=手机亮屏 / 手机亮屏.3 说明 preferenceSpecifierNamed 用 title 当
//      identifier，系统又给重复项加 ".3"，旧判重按 BCT_ROW_ID 比较失效 → 重复插行。
//      现按 identifier（含后缀）/ title 多重判重。
//   b) 二级页原用 PSListController + 重写 -specifiers，内部 _specifiers 缓存不认，
//      页面空白。现改为 UITableViewController + Grouped 表格直接显示三行。
//
// v26 优化（BCTSettingsDebug-14.log：功能 OK，但秒数不实时变化）：
//   主插件为省电 30 秒才落盘一次 state.plist，页面每秒读 plist 自然不会秒秒变。
//   现改为页面可见时以「读到的 plist 版本 + 进入时刻」为基准本地推算实时秒数，
//   plist 更新即重新对齐；不写文件、不新增后台任务，页面离开立即停定时器。
//   状态文件全部在 Library/Preferences/BatteryCycleTime，不在 Caches，
//   清理缓存不会影响计时；本插件只读不写，不产生额外后台耗电。
//
// v27 修复（BCTSettingsDebug-15.log：点开二级页闪退）+ 改名：
//   日志到 SECOND PAGE viewWillAppear 就重启进程，崩溃点在本插件新增的
//   plist 读取/推算逻辑。现全部包 @try/@catch，plist 异常回退 00:00:00，
//   并把 error 参数改为真实 NSError 指针，杜绝设置闪退。
//   插件显示名与设置页入口文字统一改为「手机亮屏」（包名不变，避免覆盖冲突）。
//
// v28 修复（BCTSettingsDebug-16.log：点开全是 0）：
//   日志 `REFRESH ERROR: -[__NSTaggedDate doubleValue]: unrecognized selector`
//   说明原版/主插件把某个时间字段写成了 NSDate，直接 -doubleValue 抛异常，
//   被 v27 的 @catch 捕获后整页回退 00:00:00。现统一用安全转换：
//   NSNumber 取 doubleValue/boolValue，NSDate 取 timeIntervalSince1970，其余为 0。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>
#include <dispatch/dispatch.h>

@interface PSListController (BCTPrivate)
- (void)pushController:(id)controller;
- (void)reloadSpecifiers;
- (void)prepareSpecifiersMetadata;
- (UITableView *)tableView;
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
- (PSSpecifier *)specifierForIndexPath:(NSIndexPath *)indexPath;
@end

#define BCT_STATE      @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"
#define BCT_ROW_ID     @"BCT_EMBEDDED_BATTERY_CYCLE_V20"
#define BCT_ROW_TITLE  @"手机亮屏"
#define BCT_ACTION     @"bctOpenEmbedded:"
static char kBCTForceReloadedKey;

// ---------------- 日志 ----------------
static NSArray *BCTLogPaths(void) {
    return @[@"/var/mobile/Library/Caches/BCTSettingsDebug.log",
             @"/var/mobile/Media/BCTSettingsDebug.log",
             @"/tmp/BCTSettingsDebug.log",
             @"/var/jb/var/mobile/Library/Caches/BCTSettingsDebug.log"];
}

static void BCTWriteDebug(NSString *text) {
    NSString *line = [text stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *path in BCTLogPaths()) {
        @try {
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:path]) {
                [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:NULL];
                [fm createFileAtPath:path contents:nil attributes:nil];
            }
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                [fh seekToEndOfFile];
                [fh writeData:data];
                [fh closeFile];
            }
        } @catch (NSException *e) { /* 日志失败绝不影响功能 */ }
    }
}

// 首次进入时 hook 可能晚于 specifiers 缓存，延迟强制刷新一次表格
static void BCTForceReloadOnce(id ctrl) {
    if (!ctrl) return;
    if (objc_getAssociatedObject(ctrl, &kBCTForceReloadedKey)) return;
    objc_setAssociatedObject(ctrl, &kBCTForceReloadedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    __weak PSListController *weakCtrl = (PSListController *)ctrl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PSListController *c = weakCtrl;
        if (!c) return;
        if ([c respondsToSelector:@selector(reloadSpecifiers)]) {
            [c reloadSpecifiers];
        }
        if ([c respondsToSelector:@selector(tableView)]) {
            [[c tableView] reloadData];
        }
        BCTWriteDebug(@"FORCE RELOAD done");
    });
}

// ---------------- 读主插件统计（只读） ----------------
// v28：原版/主插件可能把时间字段写成 NSDate，直接调 -doubleValue 会抛
// unrecognized selector（日志 REFRESH ERROR: __NSTaggedDate doubleValue），
// 导致整页回退全 0。这里统一安全转换。
static double BCTSafeDouble(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSDate class]])   return [(NSDate *)v timeIntervalSince1970];
    return 0;
}
static BOOL BCTSafeBool(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return NO;
}

static NSString *BCTFormatHMS(double sec) {
    if (sec < 0 || isnan(sec) || isinf(sec)) sec = 0;
    long t = (long)floor(sec);
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t/3600, (t%3600)/60, t%60];
}

static double BCTSecondsForKey(NSString *key) {
    NSData *data = [NSData dataWithContentsOfFile:BCT_STATE];
    if (!data || data.length == 0) return 0;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                      options:NSPropertyListImmutable
                                                       format:NULL error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return 0;
    id v = ((NSDictionary *)obj)[key];
    if (![v isKindOfClass:[NSNumber class]]) return 0;
    return [v doubleValue];
}

// ---------------- 二级页：本轮（亮屏/熄屏/合计） ----------------
// v25：弃用 PSListController + PSSpecifier 自建二级页（PSListController 的
// 内部 _specifiers 缓存不认我们重写的 -specifiers，导致页面空白）。
// 改用原生 UITableViewController + Grouped 表格，直接显示三行，稳定可靠。
@interface BCTCycleTableController : UITableViewController
@property (nonatomic, strong) NSTimer *bctTimer;
@property (nonatomic, strong) NSArray *bctValues;
@property (nonatomic) double bctBaseOn;
@property (nonatomic) double bctBaseOff;
@property (nonatomic) NSTimeInterval bctBaseTime;
@property (nonatomic) NSTimeInterval bctLastPlistTick;
@property (nonatomic) BOOL bctFrozen;
@property (nonatomic) BOOL bctOnNow;
@property (nonatomic) BOOL bctReady;
@end

@implementation BCTCycleTableController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) self.title = @"手机亮屏";
    return self;
}

- (NSDictionary *)bctReadState {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:BCT_STATE];
        if (!data || !data.length) return nil;
        NSError *err = nil;
        id obj = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:NULL error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) return nil;
        return (NSDictionary *)obj;
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"STATE READ ERROR: %@", e]);
        return nil;
    }
}

// v27：v26 在这里崩溃（日志到 SECOND PAGE viewWillAppear 就重启进程）。
// 全部包 @try/@catch，plist 异常时回退到 00:00:00，绝不让设置闪退。
// 主插件为省电每 30 秒才落盘一次，这里仍以「读到的 plist 版本 + 进入时刻」
// 为基准本地推算实时秒数；不写文件、不增加后台任务。
- (void)bctRefreshValues {
    @try {
        NSDictionary *st = [self bctReadState];
        if (!st) st = @{};
        double on  = BCTSafeDouble([st objectForKey:@"screenOnSeconds"]);
        double off = BCTSafeDouble([st objectForKey:@"screenOffSeconds"]);
        NSTimeInterval tick = BCTSafeDouble([st objectForKey:@"lastTick"]);
        BOOL active = BCTSafeBool([st objectForKey:@"active"]);
        BOOL onNow  = BCTSafeBool([st objectForKey:@"screenOnNow"]);

        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!self.bctReady || tick != self.bctLastPlistTick) {
            self.bctBaseOn = on;
            self.bctBaseOff = off;
            self.bctBaseTime = now;
            self.bctLastPlistTick = tick;
            self.bctFrozen = !active;
            self.bctOnNow = onNow;
            self.bctReady = YES;
        }
        double delta = now - self.bctBaseTime;
        if (delta < 0 || delta > 3600) delta = 0;
        double liveOn = self.bctBaseOn;
        double liveOff = self.bctBaseOff;
        if (!self.bctFrozen && delta > 0) {
            if (self.bctOnNow) liveOn += delta; else liveOff += delta;
        }
        self.bctValues = @[BCTFormatHMS(liveOn), BCTFormatHMS(liveOff),
                           BCTFormatHMS(liveOn + liveOff)];
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"REFRESH ERROR: %@", e]);
        if (!self.bctValues) {
            self.bctValues = @[@"00:00:00", @"00:00:00", @"00:00:00"];
        }
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return 3; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec { return @"本轮"; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *iden = @"BCTCycleCell";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:iden];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                    reuseIdentifier:iden];
    }
    NSArray *titles = @[@"亮屏", @"熄屏", @"合计"];
    cell.textLabel.text = titles[ip.row];
    if (ip.row < (NSInteger)self.bctValues.count) {
        cell.detailTextLabel.text = self.bctValues[ip.row];
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    BCTWriteDebug(@"SECOND PAGE viewDidLoad loaded");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    BCTWriteDebug(@"SECOND PAGE viewWillAppear");
    [self bctRefreshValues];
    if (!self.bctTimer) {
        __weak typeof(self) weakSelf = self;
        self.bctTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
                                                         block:^(NSTimer *t) {
            __strong typeof(weakSelf) self = weakSelf;
            if (self) [self bctRefreshValues];
        }];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.bctTimer invalidate];
    self.bctTimer = nil;
}

@end

// ---------------- PSLinkCell 需要的 action（合法性与兜底） ----------------
static void BCTEmbeddedOpen(id self, SEL _cmd, id spec) {
    BCTWriteDebug(@"ACTION bctOpenEmbedded fired");
    @try {
        BCTCycleTableController *vc = [[BCTCycleTableController alloc] init];
        UINavigationController *nav = [(UIViewController *)self navigationController];
        if (nav) {
            [nav pushViewController:vc animated:YES];
        } else {
            [(PSListController *)self pushController:vc];
        }
        BCTWriteDebug(@"ACTION push done");
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"ACTION ERROR: %@", e]);
    }
}

static void BCTEnsureActionMethod(Class cls) {
    if (!cls) return;
    SEL sel = NSSelectorFromString(BCT_ACTION);
    if ([cls instancesRespondToSelector:sel]) {
        // 原版插件可能已注册同名 action；强制覆盖为我们的实现，保证兜底可 push
        Method m = class_getInstanceMethod(cls, sel);
        if (m) {
            method_setImplementation(m, (IMP)BCTEmbeddedOpen);
            BCTWriteDebug([NSString stringWithFormat:@"SET ACTION %@ -> OVERRIDE",
                           NSStringFromClass(cls)]);
        }
        return;
    }
    BOOL ok = class_addMethod(cls, sel, (IMP)BCTEmbeddedOpen, "v@:@");
    BCTWriteDebug([NSString stringWithFormat:@"ADD ACTION %@ -> %@",
                   NSStringFromClass(cls), ok ? @"YES" : @"NO"]);
}

// ---------------- 运行时 hook（电池页类已加载后安装） ----------------
static IMP BCTOrigSpecifiers = NULL;
static IMP BCTOrigDidSelect  = NULL;
static BOOL BCTHooksInstalled = NO;

// v25：preferenceSpecifierNamed 会用 name（即 BCT_ROW_TITLE）当 identifier，
// 且系统给重复 identifier 自动加 ".3" 后缀，所以必须多重判重，
// 否则每点一次就多插一行「手机亮屏」。
static BOOL BCTIsMyRow(PSSpecifier *s) {
    if (![s isKindOfClass:[PSSpecifier class]]) return NO;
    NSString *sid = [s identifier] ?: @"";
    if ([sid isEqualToString:BCT_ROW_ID]) return YES;
    if ([sid isEqualToString:BCT_ROW_TITLE] ||
        [sid hasPrefix:[BCT_ROW_TITLE stringByAppendingString:@"."]]) return YES;
    id title = [s propertyForKey:@"title"];
    if ([title isKindOfClass:[NSString class]] && [title isEqualToString:BCT_ROW_TITLE]) return YES;
    return NO;
}

// 替换 -specifiers：在返回数组里直接插行（数据源级，顺序天然一致）
static NSArray *BCTNewSpecifiers(id self, SEL _cmd) {
    NSArray *orig = BCTOrigSpecifiers
        ? ((NSArray *(*)(id, SEL))BCTOrigSpecifiers)(self, _cmd) : nil;
    if (![orig isKindOfClass:[NSArray class]]) return orig;

    NSMutableArray *arr = [orig mutableCopy];

    // 去重：已有我们的行就不再插
    for (PSSpecifier *s in arr) {
        if (BCTIsMyRow(s)) return arr;
    }

    // 精确定位「电池健康」的下一行
    NSInteger at = -1;
    for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
        PSSpecifier *s = arr[i];
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:@"BATTERY_HEALTH"]) {
            at = i + 1;
            break;
        }
    }
    if (at >= 0 && at <= (NSInteger)arr.count) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:BCT_ROW_TITLE
                                                         target:self set:NULL get:NULL
                                                         detail:nil cell:PSLinkCell edit:nil];
        [row setProperty:BCT_ROW_TITLE forKey:@"title"];
        [row setProperty:BCT_ROW_ID forKey:@"identifier"];
        [row setTarget:self];
        [row setProperty:BCT_ACTION forKey:@"action"];
        [arr insertObject:row atIndex:at];
        BCTWriteDebug([NSString stringWithFormat:@"NEW SPECIFIERS inserted at %ld", (long)at]);
    }
    return arr;
}

// 替换点击：优先按 specifier identifier 判断，其次按 cell 文字，避免indexPath错位/文字为空
static void BCTNewDidSelect(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    NSString *txt = @"";
    @try {
        UITableViewCell *cell = [tv cellForRowAtIndexPath:ip];
        txt = cell.textLabel.text ?: @"";
    } @catch (NSException *e) { txt = @""; }

    NSString *sid = @"";
    @try {
        PSSpecifier *sp = nil;
        if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
            sp = [(PSListController *)self specifierAtIndexPath:ip];
        } else if ([self respondsToSelector:@selector(specifierForIndexPath:)]) {
            sp = [(PSListController *)self specifierForIndexPath:ip];
        }
        if ([sp isKindOfClass:[PSSpecifier class]]) sid = [sp identifier] ?: @"";
    } @catch (NSException *e) { sid = @""; }

    BCTWriteDebug([NSString stringWithFormat:@"DIDSELECT text=%@ id=%@ sec=%ld row=%ld",
                   txt, sid, (long)ip.section, (long)ip.row]);

    BOOL mine = [sid isEqualToString:BCT_ROW_ID] || [txt isEqualToString:BCT_ROW_TITLE];
    if (mine) {
        BCTWriteDebug(@"DIDSELECT matched -> push");
        @try {
            BCTCycleTableController *vc = [[BCTCycleTableController alloc] init];
            UINavigationController *nav = [(UIViewController *)self navigationController];
            if (nav) {
                [nav pushViewController:vc animated:YES];
            } else {
                [(PSListController *)self pushController:vc];
            }
            BCTWriteDebug(@"PUSH done");
        } @catch (NSException *e) {
            BCTWriteDebug([NSString stringWithFormat:@"PUSH ERROR: %@", e]);
        }
        // 拦截：不再调用原实现，避免系统按错位的 specifier 打开「电池健康」
        return;
    }

    if (BCTOrigDidSelect) {
        ((void (*)(id, SEL, id, id))BCTOrigDidSelect)(self, _cmd, tv, ip);
    }
}

// 只在 cls 自身实现该方法时替换；若继承自父类则给 cls 单独 addMethod，
// 避免 method_setImplementation 改到父类 PSListController 影响所有设置页。
static void BCTReplaceMethod(Class cls, SEL sel, IMP newIMP, IMP *origOut, const char *types) {
    BOOL own = NO;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        if (sel_isEqual(method_getName(list[i]), sel)) { own = YES; break; }
    }
    free(list);

    if (own) {
        Method m = class_getInstanceMethod(cls, sel);
        *origOut = method_getImplementation(m);
        method_setImplementation(m, newIMP);
    } else {
        Method pm = class_getInstanceMethod(class_getSuperclass(cls), sel);
        *origOut = pm ? method_getImplementation(pm) : NULL;
        class_addMethod(cls, sel, newIMP, types);
    }
}

static Class BCTHookedClass = Nil;

// 前置声明：reload 后需要重新调用注入
static void BCTTryInjectBatteryPage(PSListController *ctrl);

// v24：系统 reloadSpecifiers 会从原始 plist 重建数组，把插入的「手机亮屏」行清掉。
//      在原实现完成后延迟补插，解决「第一遍不显示」。
static IMP BCTOrigReloadSpecifiers = NULL;
static void BCTNewReloadSpecifiers(id self, SEL _cmd) {
    if (BCTOrigReloadSpecifiers) {
        ((void (*)(id, SEL))BCTOrigReloadSpecifiers)(self, _cmd);
    }
    NSString *cls = NSStringFromClass([self class]);
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return;
    if ([cls isEqualToString:@"BatteryHealthUIController"]) return;
    __weak id weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id c = weakSelf;
        if (c) BCTTryInjectBatteryPage((PSListController *)c);
    });
}

static void BCTInstallDynamicHooks(Class cls) {
    if (!cls) return;

    if (!BCTHooksInstalled) {
        BCTEnsureActionMethod(cls);

        BCTReplaceMethod(cls, @selector(reloadSpecifiers),
                         (IMP)BCTNewReloadSpecifiers, &BCTOrigReloadSpecifiers, "v@:");
        BCTWriteDebug(@"HOOK -reloadSpecifiers installed");

        BCTReplaceMethod(cls, @selector(tableView:didSelectRowAtIndexPath:),
                         (IMP)BCTNewDidSelect, &BCTOrigDidSelect, "v@:@@");
        BCTWriteDebug(@"HOOK -didSelect installed");

        BCTHooksInstalled = (BCTOrigDidSelect != NULL);
        BCTHookedClass = cls;
        BCTWriteDebug([NSString stringWithFormat:@"DYNAMIC HOOKS %@",
                       BCTHooksInstalled ? @"READY" : @"PARTIAL"]);
        return;
    }

    // 每次重新进入页面，确认 didSelect 没有被后来加载的其他插件覆盖
    if (cls == BCTHookedClass && BCTOrigDidSelect) {
        Method m = class_getInstanceMethod(cls, @selector(tableView:didSelectRowAtIndexPath:));
        if (m && method_getImplementation(m) != (IMP)BCTNewDidSelect) {
            method_setImplementation(m, (IMP)BCTNewDidSelect);
            BCTWriteDebug(@"RE-INSTALL didSelect");
        }
    }
}

// 用系统认可的 insertContiguousSpecifiers 写入 PSListController 内部缓存并刷新表格
static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    NSString *cls = NSStringFromClass([ctrl class]);
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return;
    if ([cls isEqualToString:@"BatteryHealthUIController"]) return;

    BCTInstallDynamicHooks([ctrl class]);

    NSArray *specs = [ctrl specifiers];
    if (![specs isKindOfClass:[NSArray class]]) return;

    // 实时判重：当前数组里已有我们的行就不再插（不用永久标记，
    // 因为 reloadSpecifiers 或其他插件可能把行清掉，下次进入要能补回来）
    for (PSSpecifier *s in specs) {
        if (BCTIsMyRow(s)) return;
    }

    NSInteger at = -1;
    for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
        PSSpecifier *s = specs[i];
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:@"BATTERY_HEALTH"]) {
            at = i + 1;
            break;
        }
    }
    if (at < 0 || at > (NSInteger)specs.count) return;

    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:BCT_ROW_TITLE
                                                      target:ctrl set:NULL get:NULL
                                                      detail:nil cell:PSLinkCell edit:nil];
    [row setProperty:BCT_ROW_TITLE forKey:@"title"];
    [row setProperty:BCT_ROW_ID forKey:@"identifier"];
    [row setTarget:ctrl];
    [row setProperty:BCT_ACTION forKey:@"action"];
    // v24：PSLinkCell 必须显式 enabled，并给出 detail 类名，否则渲染成灰色禁用行且不可点
    [row setProperty:@YES forKey:@"enabled"];
    [row setProperty:@"BCTCycleTableController" forKey:@"detail"];

    if (![ctrl respondsToSelector:@selector(insertContiguousSpecifiers:atIndex:animated:)]) return;
    [ctrl insertContiguousSpecifiers:@[row] atIndex:at animated:NO];
    if ([ctrl respondsToSelector:@selector(prepareSpecifiersMetadata)]) {
        [ctrl prepareSpecifiersMetadata];
    }
    BCTWriteDebug([NSString stringWithFormat:@"INJECT V28 at %ld", (long)at]);
}

%hook PSListController

- (void)viewDidLoad {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(didLoad) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(willAppear) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(didAppear) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

%end

%ctor {
    %init;
    @autoreleasepool {
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTEmbedded v28 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
