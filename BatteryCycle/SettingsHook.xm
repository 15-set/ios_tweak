// BatteryCycleSettings.xm v9 (v15)
// 入口：设置 → 电池 → 电池健康(BATTERY_HEALTH) 下一行，纯文字「电池周期」。
// 关键修复：BatteryUIController 覆盖了 tableView:didSelectRowAtIndexPath: 且不调 super，
//           只 hook PSListController 拦不到点击 —— 本次额外直接 hook BatteryUIController 本身。
// 二级页：hook 点击后手动 pushController:，用已验证可显示的 -specifiers 重写方式。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>

// iOS 15 电池页真实控制器（日志确认 BatteryUIController）
@interface BatteryUIController : PSListController
@end

// Preferences 私有方法，头文件未公开，手动声明以便编译
@interface PSListController (BCTPrivate)
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)pushController:(id)controller;
- (void)prepareSpecifiersMetadata;
@end

#define BCT_STATE @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"
#define BCT_ROW_ID @"BCT_EMBEDDED_BATTERY_CYCLE"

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
        } @catch (NSException *e) { /* 日志失败绝不影响功能 */ }
    }
}

static NSString *BCTSpecInfo(PSSpecifier *s) {
    NSString *name = [s name] ?: @"-";
    NSString *ident = [s identifier] ?: @"-";
    id tv = [s propertyForKey:@"title"];
    NSString *title = [tv isKindOfClass:[NSString class]] ? tv : @"-";
    return [NSString stringWithFormat:@"name=%@ id=%@ title=%@", name, ident, title];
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

// ---------------- 在电池页插入入口 ----------------

static const char kBCTInjectedKey = 0;
static const char kBCTLoggedKey = 0;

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
        for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
            id s = specs[i];
            if ([s isKindOfClass:[PSSpecifier class]]) {
                BCTWriteDebug([NSString stringWithFormat:@"  [%ld] %@", (long)i, BCTSpecInfo(s)]);
            }
        }
    }

    if (objc_getAssociatedObject(ctrl, &kBCTInjectedKey)) return;

    NSInteger insertAt = -1;
    for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
        PSSpecifier *s = specs[i];
        if (![s isKindOfClass:[PSSpecifier class]]) continue;
        NSString *ident = [s identifier] ?: @"";
        if ([ident isEqualToString:@"BATTERY_HEALTH"]) {
            insertAt = i + 1;
            BCTWriteDebug([NSString stringWithFormat:@"MATCH BATTERY_HEALTH at %ld in %@",
                           (long)i, cls]);
            break;
        }
    }

    if (insertAt < 0 || insertAt > (NSInteger)specs.count) return;

    objc_setAssociatedObject(ctrl, &kBCTInjectedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:@"电池周期"
                                                     target:ctrl
                                                        set:NULL
                                                        get:NULL
                                                     detail:nil
                                                       cell:PSLinkCell
                                                       edit:nil];
    [row setProperty:@"电池周期" forKey:@"title"];
    [row setProperty:BCT_ROW_ID forKey:@"identifier"];
    // 双保险：detail 指向本 dylib 内的二级页类，不设 bundle（类已在进程内），
    // 让系统自动 push 也能生效；若被我们的 didSelect hook 拦下则不重复 push。
    [row setProperty:@"BCTCycleListController" forKey:@"detail"];
    [row setProperty:@YES forKey:@"isController"];

    [ctrl insertContiguousSpecifiers:@[row] atIndex:insertAt animated:NO];
    BOOL didMeta = NO;
    if ([ctrl respondsToSelector:@selector(prepareSpecifiersMetadata)]) {
        [ctrl performSelector:@selector(prepareSpecifiersMetadata)];
        didMeta = YES;
    }
    BCTWriteDebug([NSString stringWithFormat:@"INJECTED into %@ at index %ld metadata=%@",
                   cls, (long)insertAt, didMeta ? @"YES" : @"NO"]);
}

// ---------------- 点击处理（供父类与电池页共用） ----------------
// 返回 YES 表示已处理（我们自己的行），调用方应直接 return 不再 %orig。
static BOOL BCTHandleDidSelect(PSListController *ctrl, UITableView *tv, NSIndexPath *ip) {
    PSSpecifier *spec = nil;
    @try { spec = [ctrl specifierAtIndexPath:ip]; } @catch (NSException *e) { spec = nil; }
    BCTWriteDebug([NSString stringWithFormat:@"DIDSELECT row=%ld id=%@ cls=%@",
                   (long)[ip row], [spec identifier] ?: @"-", NSStringFromClass([ctrl class])]);
    if (spec && [[spec identifier] isEqualToString:BCT_ROW_ID]) {
        BCTWriteDebug([NSString stringWithFormat:@"DIDSELECT BCT row in %@ -> manual push",
                       NSStringFromClass([ctrl class])]);
        @try {
            BCTCycleListController *vc = [[BCTCycleListController alloc] init];
            [ctrl pushController:vc];
            [tv deselectRowAtIndexPath:ip animated:YES];
            BCTWriteDebug(@"MANUAL PUSH done");
        } @catch (NSException *e) {
            BCTWriteDebug([NSString stringWithFormat:@"MANUAL PUSH ERROR: %@", e]);
        }
        return YES;
    }
    return NO;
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

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (BCTHandleDidSelect(self, tableView, indexPath)) return;
    %orig;
}

%end

// 关键：BatteryUIController 自己覆盖了 didSelect 且不调 super，必须直接 hook 它
%hook BatteryUIController

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (BCTHandleDidSelect(self, tableView, indexPath)) return;
    %orig;
}

%end

%ctor {
    %init;
    @autoreleasepool {
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTSettings v9 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
