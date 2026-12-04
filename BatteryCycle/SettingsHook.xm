// BatteryCycleEmbeddedSettings.xm v24 — 独立插件「电池内嵌」
//
// 作用：在「设置 → 电池 → 电池健康」下方插入一行纯文字入口「电池内嵌」，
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
//      现补 enabled=YES、detail=BCTCycleListController（告诉系统这是可 push 的链接行）。
//   b) 第一遍不显示是因为系统随后 reloadSpecifiers 从原始 plist 重建数组，把插入行清掉；
//      现 hook 电池页的 -reloadSpecifiers，在系统重建后延迟补插；
//      并在 -viewDidAppear: 也注入一次，保证首次进入即显示。
//   c) 若原版插件已注册同名 action，强制把该 selector 的实现覆盖为我们的实现，
//      确保点击兜底可用。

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
#define BCT_ROW_TITLE  @"电池内嵌"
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
@interface BCTCycleListController : PSListController
@property (nonatomic, strong) NSArray *bctSpecs;
@property (nonatomic, strong) NSTimer *bctTimer;
@end

@implementation BCTCycleListController

- (NSArray *)specifiers {
    if (!self.bctSpecs) {
        PSSpecifier *on = [PSSpecifier preferenceSpecifierNamed:@"亮屏" target:self
                                                            set:NULL get:@selector(bctOnValue)
                                                         detail:nil cell:PSStaticTextCell edit:nil];
        [on setProperty:@"亮屏" forKey:@"title"];
        [on setProperty:@"BCT_SCREEN_ON" forKey:@"identifier"];

        PSSpecifier *off = [PSSpecifier preferenceSpecifierNamed:@"熄屏" target:self
                                                             set:NULL get:@selector(bctOffValue)
                                                          detail:nil cell:PSStaticTextCell edit:nil];
        [off setProperty:@"熄屏" forKey:@"title"];
        [off setProperty:@"BCT_SCREEN_OFF" forKey:@"identifier"];

        PSSpecifier *total = [PSSpecifier preferenceSpecifierNamed:@"合计" target:self
                                                               set:NULL get:@selector(bctTotalValue)
                                                            detail:nil cell:PSStaticTextCell edit:nil];
        [total setProperty:@"合计" forKey:@"title"];
        [total setProperty:@"BCT_TOTAL" forKey:@"identifier"];

        self.bctSpecs = @[on, off, total];
    }
    return self.bctSpecs;
}

- (NSString *)bctOnValue  { return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds")); }
- (NSString *)bctOffValue { return BCTFormatHMS(BCTSecondsForKey(@"screenOffSeconds")); }
- (NSString *)bctTotalValue {
    return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds") + BCTSecondsForKey(@"screenOffSeconds"));
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"电池内嵌";
    BCTWriteDebug(@"SECOND PAGE viewDidLoad loaded");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    BCTWriteDebug(@"SECOND PAGE viewWillAppear");
    if (!self.bctTimer) {
        __weak typeof(self) weakSelf = self;
        self.bctTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
                                                         block:^(NSTimer *t) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            for (PSSpecifier *s in [self specifiers]) {
                [self reloadSpecifier:s animated:NO];
            }
        }];
    }
    [self.bctTimer fire];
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
        BCTCycleListController *vc = [[BCTCycleListController alloc] init];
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

// 替换 -specifiers：在返回数组里直接插行（数据源级，顺序天然一致）
static NSArray *BCTNewSpecifiers(id self, SEL _cmd) {
    NSArray *orig = BCTOrigSpecifiers
        ? ((NSArray *(*)(id, SEL))BCTOrigSpecifiers)(self, _cmd) : nil;
    if (![orig isKindOfClass:[NSArray class]]) return orig;

    NSMutableArray *arr = [orig mutableCopy];

    // 去重：已有我们的行就不再插
    for (PSSpecifier *s in arr) {
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:BCT_ROW_ID]) {
            return arr;
        }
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
            BCTCycleListController *vc = [[BCTCycleListController alloc] init];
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

// v24：系统 reloadSpecifiers 会从原始 plist 重建数组，把插入的「电池内嵌」行清掉。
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
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:BCT_ROW_ID]) {
            return;
        }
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
    [row setProperty:@"BCTCycleListController" forKey:@"detail"];

    if (![ctrl respondsToSelector:@selector(insertContiguousSpecifiers:atIndex:animated:)]) return;
    [ctrl insertContiguousSpecifiers:@[row] atIndex:at animated:NO];
    if ([ctrl respondsToSelector:@selector(prepareSpecifiersMetadata)]) {
        [ctrl prepareSpecifiersMetadata];
    }
    BCTWriteDebug([NSString stringWithFormat:@"INJECT V24 at %ld", (long)at]);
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
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTEmbedded v24 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
