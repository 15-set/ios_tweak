// BatteryCycleSettings.xm v5
// 只在「设置 → 电池」页(BatteryUIController)插入一行「电池周期」纯文字入口，
// 精确位置：identifier=BATTERY_HEALTH(电池健康) 的下一行。
// 二级页自建，但这次用 insertContiguousSpecifiers 真正写入 PSListController 内部数组，
// 解决 v9 只重写 -specifiers 导致 iOS 15 表格空白的问题；不再加载旧 PreferenceBundle。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>

#define BCT_STATE @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"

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
@property (nonatomic, strong) NSTimer *bctTimer;
@property (nonatomic, assign) BOOL bctBuilt;
@end

@implementation BCTCycleListController

- (NSArray *)bctBuildSpecs {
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

    return @[on, off, total];
}

- (NSString *)bctOnValue    { return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds")); }
- (NSString *)bctOffValue   { return BCTFormatHMS(BCTSecondsForKey(@"screenOffSeconds")); }
- (NSString *)bctTotalValue {
    return BCTFormatHMS(BCTSecondsForKey(@"screenOnSeconds") + BCTSecondsForKey(@"screenOffSeconds"));
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"电池周期";
    // 关键：必须真正写入 PSListController 的内部数组，只重写 -specifiers 在 iOS 15 会空白。
    if (!self.bctBuilt) {
        self.bctBuilt = YES;
        [self insertContiguousSpecifiers:[self bctBuildSpecs] atIndex:0 animated:NO];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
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

    // 只认电池页的 BATTERY_HEALTH；根页 BATTERY_USAGE 和已有“电池周期”都不会命中。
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
                                                     detail:[BCTCycleListController class]
                                                       cell:PSLinkCell
                                                       edit:nil];
    [row setProperty:@"电池周期" forKey:@"title"];
    [row setProperty:@"BCT_EMBEDDED_BATTERY_CYCLE" forKey:@"identifier"];

    [ctrl insertContiguousSpecifiers:@[row] atIndex:insertAt animated:NO];
    BCTWriteDebug([NSString stringWithFormat:@"INJECTED into %@ at index %ld",
                   cls, (long)insertAt]);
}

%hook PSListController

- (void)viewDidLoad {
    %orig;
    @try {
        BCTTryInjectBatteryPage(self);
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"INJECT ERROR(didLoad) in %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try {
        BCTTryInjectBatteryPage(self);
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"INJECT ERROR(willAppear) in %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

%end

%ctor {
    %init;
    @autoreleasepool {
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTSettings v5 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
