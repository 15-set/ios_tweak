// BatteryCycleSettings.xm
// 把「电池周期」内嵌到 设置 → 电池 页面，位置在「电池健康」下方。
// 注入目标 com.apple.Preferences，只 hook PSListController 基类：
//   - 不依赖 iOS 15 电池页的私有类名（各版本类名不同）
//   - 靠「电池健康 / Battery Health / BatteryHealth」特征定位插入点
//   - 即使匹配失败也什么都不做，绝不让设置 App 崩溃
//   - 与 SpringBoard 里的计时 dylib 完全独立，出问题只影响设置 App，不会白苹果
//
// 二级页只显示本轮模块三行：亮屏 / 熄屏 / 合计，数据读自
// /var/mobile/Library/Preferences/BatteryCycleTime/state.plist，每秒刷新。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>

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

// ---------------- 二级页：本轮模块 ----------------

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

        PSSpecifier *off = [PSSpecifier preferenceSpecifierNamed:@"熄屏"
                                                         target:self
                                                            set:NULL
                                                            get:@selector(bctOffValue)
                                                         detail:nil
                                                           cell:PSStaticTextCell
                                                           edit:nil];
        [off setProperty:@"熄屏" forKey:@"title"];

        PSSpecifier *total = [PSSpecifier preferenceSpecifierNamed:@"合计"
                                                           target:self
                                                              set:NULL
                                                              get:@selector(bctTotalValue)
                                                           detail:nil
                                                             cell:PSStaticTextCell
                                                             edit:nil];
        [total setProperty:@"合计" forKey:@"title"];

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

static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    if (![ctrl isKindOfClass:[PSListController class]]) return;

    // 防重复：viewWillAppear 会被多次调用
    if (objc_getAssociatedObject(ctrl, &kBCTInjectedKey)) return;

    NSArray *specs = [ctrl specifiers];
    if (![specs isKindOfClass:[NSArray class]] || specs.count == 0) return;

    NSInteger insertAt = -1;
    BOOL isBatteryPage = NO;

    // 主判据：specifier 里出现「电池健康」/ Battery Health / BatteryHealth
    for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
        PSSpecifier *s = specs[i];
        if (![s isKindOfClass:[PSSpecifier class]]) continue;
        NSString *name = [s name] ?: @"";
        NSString *ident = [s identifier] ?: @"";
        if ([name rangeOfString:@"电池健康"].location != NSNotFound ||
            [name rangeOfString:@"Battery Health" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ident rangeOfString:@"BatteryHealth" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [ident rangeOfString:@"battery_health" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            isBatteryPage = YES;
            insertAt = i + 1;   // 电池健康下方
            break;
        }
    }

    // 兜底判据：类名含 Battery（某些版本 specifier 名是本地化 key）
    if (!isBatteryPage) {
        NSString *cls = NSStringFromClass([ctrl class]);
        if ([cls rangeOfString:@"Battery" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            isBatteryPage = YES;
        }
    }
    if (!isBatteryPage) return;
    if (insertAt < 0 || insertAt > (NSInteger)specs.count) insertAt = (NSInteger)specs.count;

    objc_setAssociatedObject(ctrl, &kBCTInjectedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:@"电池周期"
                                                     target:ctrl
                                                        set:NULL
                                                        get:NULL
                                                     detail:[BCTCycleListController class]
                                                       cell:PSLinkCell
                                                       edit:nil];
    [row setProperty:@"电池周期" forKey:@"title"];
    [ctrl insertContiguousSpecifiers:@[row] atIndex:insertAt animated:NO];
}

%hook PSListController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try {
        BCTTryInjectBatteryPage(self);
    } @catch (NSException *e) {
        NSLog(@"[BatteryCycleSettings] inject failed: %@", e);
    }
}

%end
