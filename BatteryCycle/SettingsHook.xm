// BatteryCycleSettings.xm v10 (v16)
// 入口：设置 → 电池 → 电池健康(BATTERY_HEALTH) 下一行，纯文字「电池周期」。
//
// 本次重构（针对前几版点击一闪即退的根因）：
//  1) 不再用 insertContiguousSpecifiers:atIndex:animated: —— 它维护独立插入数组，
//     导致 indexPath 与 specifiers 索引错位，点击取到 BATTERY_HEALTH 而非我们的行。
//     改为 hook 电池页 -specifiers，把行直接插进返回数组，索引天然一致。
//  2) 不再依赖 detail Class 自动 push（电池页里失效）。改用 specifier 的 action
//     机制：行设 action=bctOpenCycle: + target=controller，点击时系统自动调用，
//     方法实现由 ctor 里 class_addMethod 注入到电池页控制器。这正是 HotspotPro 用的机制。
//  3) didSelect hook 仅写诊断日志，不干预，避免重复 push。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>

@interface BatteryUIController : PSListController
@end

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

// ---------------- 电池页行插入（hook -specifiers） ----------------

static const char kBCTLoggedKey = 0;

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
    // 用 action 机制代替 detail push：点击时系统调 target 的 bctOpenCycle:
    [row setTarget:target];
    [row setProperty:BCT_ACTION forKey:@"action"];
    return row;
}

static NSArray *BCTInjectIntoSpecifiers(id ctrl, NSArray *orig) {
    NSString *cls = NSStringFromClass([ctrl class]);
    if (![orig isKindOfClass:[NSArray class]]) return orig;
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return orig;
    if ([ctrl isKindOfClass:[BCTCycleListController class]]) return orig;

    for (PSSpecifier *s in orig) {
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:BCT_ROW_ID]) {
            return orig; // 已插入
        }
    }

    if (!objc_getAssociatedObject(ctrl, &kBCTLoggedKey)) {
        objc_setAssociatedObject(ctrl, &kBCTLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        BCTWriteDebug([NSString stringWithFormat:@"==== PANE %@ (%lu specs) ====",
                       cls, (unsigned long)orig.count]);
    }

    NSInteger insertAt = -1;
    for (NSInteger i = 0; i < (NSInteger)orig.count; i++) {
        PSSpecifier *s = orig[i];
        if (![s isKindOfClass:[PSSpecifier class]]) continue;
        if ([[s identifier] isEqualToString:@"BATTERY_HEALTH"]) {
            insertAt = i + 1;
            break;
        }
    }
    if (insertAt < 0 || insertAt > (NSInteger)orig.count) return orig;

    NSMutableArray *m = [orig mutableCopy];
    [m insertObject:BCTMakeRow(ctrl) atIndex:insertAt];
    BCTWriteDebug([NSString stringWithFormat:@"INJECTED via -specifiers into %@ at index %ld",
                   cls, (long)insertAt]);
    return [m copy];
}

// ---------------- action 实现（注入到电池页控制器） ----------------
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

%hook BatteryUIController

- (NSArray *)specifiers {
    NSArray *orig = %orig;
    return BCTInjectIntoSpecifiers(self, orig);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    BCTWriteDebug([NSString stringWithFormat:@"DIDSELECT row=%ld cls=%@",
                   (long)[indexPath row], NSStringFromClass([self class])]);
    %orig;
}

%end

%ctor {
    %init;
    @autoreleasepool {
        Class bc = objc_getClass("BatteryUIController");
        BOOL added = NO;
        if (bc) {
            added = class_addMethod(bc, NSSelectorFromString(BCT_ACTION),
                                    (IMP)BCTOpenCycle, "v@:@");
        }
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTSettings v10 loaded pid=%d actionAdded=%@",
                       getpid(), added ? @"YES" : @"NO"]);
    }
}
