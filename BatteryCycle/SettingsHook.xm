// BatteryCycleSettings.xm v11 (v17)
// 入口：设置 → 电池 → 电池健康(BATTERY_HEALTH) 下一行，纯文字「电池周期」。
//
// v16 失败根因：%ctor 里 objc_getClass("BatteryUIController") 返回 nil（该类延迟加载），
//   导致 %hook BatteryUIController 完全没注册，actionAdded=NO，入口消失。
// v17 修复：
//   1) hook 一律挂在启动时就存在的 PSListController 上（已验证 viewDidLoad 能抓到电池页）。
//   2) 在 viewDidLoad 抓到电池页、类已加载后，用 class_addMethod 动态给该类加 bctOpenCycle:。
//   3) 行用 PSLinkCell + action=bctOpenCycle: + target=ctrl，点击由系统 specifier 机制调用。
//   4) 不设 detail，避免 detail 自动 push 失败导致的“一闪退回”。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>

@interface PSListController (BCTPrivate)
- (void)pushController:(id)controller;
@end

#define BCT_STATE @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"
#define BCT_ROW_ID @"BCT_EMBEDDED_BATTERY_CYCLE"
#define BCT_ACTION @"bctOpenCycle:"

static NSString *BCTFormatHMS(double sec) {
    if (sec < 0 || isnan(sec) || isinf(sec)) sec = 0;
    long t = (long)floor(sec);
    long h = t / 3600;
    long m = (t % 3600) / 60;
    long s = t % 60;
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld", h, m, s];
}

static NSDictionary *BCTReadState(void) {
    NSData *data = [NSData dataWithContentsOfFile:BCT_STATE];
    if (!data || data.length == 0) return nil;
    NSError *err = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                      options:NSPropertyListImmutable
                                                       format:NULL
                                                        error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    return (NSDictionary *)obj;
}

static double BCTSecondsForKey(NSString *key) {
    NSDictionary *s = BCTReadState();
    if (!s) return 0;
    id v = s[key];
    if (![v isKindOfClass:[NSNumber class]]) return 0;
    return [v doubleValue];
}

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
        } @catch (NSException *e) { /* ignore */ }
    }
}

// ---------------- 二级页：本轮（亮屏/熄屏/合计） ----------------

@interface BCTCycleListController : PSListController
@property (nonatomic, strong) NSArray *bctSpecs;
@property (nonatomic, strong) NSTimer *bctTimer;
@end

@implementation BCTCycleListController

- (NSArray *)specifiers {
    if (!self.bctSpecs) {
        PSSpecifier *on = [PSSpecifier preferenceSpecifierNamed:@"亮屏"
                                                        target:self
                                                           set:NULL
                                                           get:@selector(bctOnValue)
                                                        detail:nil
                                                          cell:PSStaticTextCell
                                                          edit:nil];
        [on setProperty:@"亮屏" forKey:@"title"];
        [on setProperty:@"BCT_SCREEN_ON" forKey:@"identifier"];

        PSSpecifier *off = [PSSpecifier preferenceSpecifierNamed:@"熄屏"
                                                         target:self
                                                            set:NULL
                                                            get:@selector(bctOffValue)
                                                         detail:nil
                                                           cell:PSStaticTextCell
                                                           edit:nil];
        [off setProperty:@"熄屏" forKey:@"title"];
        [off setProperty:@"BCT_SCREEN_OFF" forKey:@"identifier"];

        PSSpecifier *total = [PSSpecifier preferenceSpecifierNamed:@"合计"
                                                           target:self
                                                              set:NULL
                                                              get:@selector(bctTotalValue)
                                                           detail:nil
                                                             cell:PSStaticTextCell
                                                             edit:nil];
        [total setProperty:@"合计" forKey:@"title"];
        [total setProperty:@"BCT_TOTAL" forKey:@"identifier"];

        self.bctSpecs = @[on, off, total];
    }
    return self.bctSpecs;
}

- (NSString *)bctOnValue    { return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds")); }
- (NSString *)bctOffValue   { return BCTFormatHMS(BCTSecondsForKey(@"screenOffSeconds")); }
- (NSString *)bctTotalValue {
    return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds") + BCTSecondsForKey(@"screenOffSeconds"));
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"电池周期";
    BCTWriteDebug(@"SECOND PAGE viewDidLoad loaded");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    BCTWriteDebug(@"SECOND PAGE viewWillAppear");
    if (!self.bctTimer) {
        __weak typeof(self) weakSelf = self;
        self.bctTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                       repeats:YES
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

// ---------------- action 实现 ----------------
static void BCTOpenCycle(id self, SEL _cmd, id spec) {
    BCTWriteDebug(@"ACTION bctOpenCycle fired");
    @try {
        BCTCycleListController *vc = [[BCTCycleListController alloc] init];
        [self performSelector:@selector(pushController:) withObject:vc];
        BCTWriteDebug(@"ACTION push done");
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"ACTION ERROR: %@", e]);
    }
}

// 给指定类动态添加 action 方法（此时类已加载）
static BOOL BCTEnsureActionMethod(Class cls) {
    if (!cls) return NO;
    SEL sel = NSSelectorFromString(BCT_ACTION);
    if ([cls instancesRespondToSelector:sel]) return YES;
    BOOL ok = class_addMethod(cls, sel, (IMP)BCTOpenCycle, "v@:@");
    BCTWriteDebug([NSString stringWithFormat:@"ADD ACTION to %@ -> %@",
                   NSStringFromClass(cls), ok ? @"YES" : @"NO"]);
    return ok;
}

// ---------------- 电池页行插入 ----------------
static const char kBCTLoggedKey = 0;
static const char kBCTActionKey = 0;

static PSSpecifier *BCTMakeRow(id target) {
    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:@"电池周期"
                                                     target:target
                                                        set:NULL
                                                        get:NULL
                                                     detail:nil
                                                       cell:PSLinkCell
                                                       edit:nil];
    [row setProperty:@"电池周期" forKey:@"title"];
    [row setProperty:BCT_ROW_ID forKey:@"identifier"];
    [row setTarget:target];
    [row setProperty:BCT_ACTION forKey:@"action"];
    return row;
}

static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    if (![ctrl isKindOfClass:[PSListController class]]) return;
    if ([ctrl isKindOfClass:[BCTCycleListController class]]) return;

    NSString *cls = NSStringFromClass([ctrl class]);
    NSArray *specs = [ctrl specifiers];
    if (![specs isKindOfClass:[NSArray class]]) specs = @[];

    if (!objc_getAssociatedObject(ctrl, &kBCTLoggedKey)) {
        objc_setAssociatedObject(ctrl, &kBCTLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BCTWriteDebug([NSString stringWithFormat:@"==== PANE %@ (%lu specs) ====",
                       cls, (unsigned long)specs.count]);
    }

    // 只处理电池页控制器
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return;

    // 类此时已加载，动态注入 action 方法（只加一次）
    if (!objc_getAssociatedObject(ctrl, &kBCTActionKey)) {
        BCTEnsureActionMethod([ctrl class]);
        objc_setAssociatedObject(ctrl, &kBCTActionKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // 已含我们的行则不重复插
    for (PSSpecifier *s in specs) {
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:BCT_ROW_ID]) {
            return;
        }
    }

    NSInteger insertAt = -1;
    for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
        PSSpecifier *s = specs[i];
        if (![s isKindOfClass:[PSSpecifier class]]) continue;
        if ([[s identifier] isEqualToString:@"BATTERY_HEALTH"]) {
            insertAt = i + 1;
            break;
        }
    }
    if (insertAt < 0 || insertAt > (NSInteger)specs.count) return;

    // 用 insertContiguousSpecifiers 重建映射（v14 已验证能修好点击错位）
    PSSpecifier *row = BCTMakeRow(ctrl);
    [ctrl insertContiguousSpecifiers:@[row] atIndex:insertAt animated:NO];
    if ([ctrl respondsToSelector:NSSelectorFromString(@"prepareSpecifiersMetadata")]) {
        [ctrl performSelector:NSSelectorFromString(@"prepareSpecifiersMetadata")];
    }
    BCTWriteDebug([NSString stringWithFormat:@"INJECTED into %@ at index %ld + metadata",
                   cls, (long)insertAt]);
}

%hook PSListController

- (void)viewDidLoad {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"INJECT ERROR(didLoad) in %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"INJECT ERROR(willAppear) in %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

%end

%ctor {
    %init;
    @autoreleasepool {
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTSettings v11 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
