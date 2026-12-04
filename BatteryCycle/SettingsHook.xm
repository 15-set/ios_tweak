// BatteryCycleSettings.xm v2
// 把「电池周期」内嵌到 设置 → 电池 页面，位置在「电池健康」下方。
// 注入目标 com.apple.Preferences，hook PSListController 基类：
//   - 不依赖 iOS 15 电池页的私有类名（各版本类名不同）
//   - 识别条件放宽：specifier 英文 name/identifier/title（BATTERY_USAGE/Battery/battery_health/
//     电池健康…）+ 控制器类名含 Battery，任一命中即可
//   - 每次进入任意设置页把类名 + 所有 specifier 写入诊断日志，便于确认 iOS 15.3.1 电池页真实结构
//   - 匹配失败也什么都不做，绝不让设置 App 崩溃
//   - 与 SpringBoard 计时 dylib 完全独立，出问题只影响设置 App，不会白苹果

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

// ---------------- 诊断日志（多路径，roothide/rootless 都能拿到） ----------------

static NSArray *BCTLogPaths(void) {
    return @[@"/var/mobile/Library/Caches/BCTSettingsDebug.log",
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

static BOOL BCTContains(NSString *s, NSString *sub) {
    return s && [s rangeOfString:sub options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static NSString *BCTSpecInfo(PSSpecifier *s) {
    NSString *name = [s name] ?: @"-";
    NSString *ident = [s identifier] ?: @"-";
    id tv = [s propertyForKey:@"title"];
    NSString *title = [tv isKindOfClass:[NSString class]] ? tv : @"-";
    return [NSString stringWithFormat:@"name=%@ id=%@ title=%@", name, ident, title];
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
static const char kBCTLoggedKey = 0;

static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    if (![ctrl isKindOfClass:[PSListController class]]) return;

    NSString *cls = NSStringFromClass([ctrl class]);
    NSArray *specs = [ctrl specifiers];
    if (![specs isKindOfClass:[NSArray class]]) specs = @[];

    // 诊断：每个 pane 只记录一次（类名 + 全部 specifier）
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

    // 防重复插入
    if (objc_getAssociatedObject(ctrl, &kBCTInjectedKey)) return;

    NSInteger insertAt = -1;
    BOOL isBatteryPage = NO;

    // 判据1：控制器类名含 Battery
    if (BCTContains(cls, @"Battery")) {
        isBatteryPage = YES;
        insertAt = (NSInteger)specs.count;
        BCTWriteDebug([NSString stringWithFormat:@"MATCH by class: %@", cls]);
    }

    // 判据2：specifier 英文 name/identifier/title 命中电池相关标识
    for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
        PSSpecifier *s = specs[i];
        if (![s isKindOfClass:[PSSpecifier class]]) continue;
        NSString *name = [s name] ?: @"";
        NSString *ident = [s identifier] ?: @"";
        id tv = [s propertyForKey:@"title"];
        NSString *title = [tv isKindOfClass:[NSString class]] ? tv : @"";
        NSArray *keys = @[@"BATTERY_USAGE", @"BatteryUsage", @"Battery", @"battery",
                          @"battery_health", @"BatteryHealth", @"电池", @"电池健康"];
        BOOL hit = NO;
        for (NSString *k in keys) {
            if (BCTContains(name, k) || BCTContains(ident, k) || BCTContains(title, k)) {
                hit = YES; break;
            }
        }
        if (hit) {
            isBatteryPage = YES;
            insertAt = i + 1;   // 命中的那一项下方
            BCTWriteDebug([NSString stringWithFormat:@"MATCH by spec[%ld]: %@", (long)i, BCTSpecInfo(s)]);
            break;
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
    BCTWriteDebug([NSString stringWithFormat:@"INJECTED into %@ at index %ld", cls, (long)insertAt]);
}

%hook PSListController

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try {
        BCTTryInjectBatteryPage(self);
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"INJECT ERROR in %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}

%end
