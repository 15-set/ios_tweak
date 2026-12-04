// BatteryCycleSettings.xm v4
// 只在「设置 → 电池」页(BatteryUIController)插入一行「电池周期」纯文字入口，
// 精确位置：identifier=BATTERY_HEALTH(电池健康) 的下一行。
// 不再匹配 BATTERY_USAGE(根页的“电池”入口)，也不再匹配“电池周期”自身。
// 二级页直接复用已存在的 PreferenceLoader bundle：BatteryCycleTimeSettingsController，
// 避免自建 PSListController 子类在 iOS 15 上出现空白页。

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <unistd.h>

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

static const char kBCTInjectedKey = 0;
static const char kBCTLoggedKey = 0;

static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    if (![ctrl isKindOfClass:[PSListController class]]) return;

    NSString *cls = NSStringFromClass([ctrl class]);
    NSArray *specs = [ctrl specifiers];
    if (![specs isKindOfClass:[NSArray class]]) specs = @[];

    // 每个 pane 只记一次日志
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

    // 精确定位：只认 BATTERY_HEALTH 这一行（电池页），
    // 根页的 BATTERY_USAGE 与 PreferenceLoader 的“电池周期”都不会命中。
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

    // 兜底：确实是电池页控制器，且有 BATTERY_HEALTH_ID 分组时，插在该分组后。
    if (insertAt < 0 && [cls rangeOfString:@"BatteryUI"].location != NSNotFound) {
        for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
            PSSpecifier *s = specs[i];
            if (![s isKindOfClass:[PSSpecifier class]]) continue;
            NSString *ident = [s identifier] ?: @"";
            if ([ident isEqualToString:@"BATTERY_HEALTH_ID"]) {
                insertAt = i + 1;
                BCTWriteDebug([NSString stringWithFormat:@"FALLBACK BATTERY_HEALTH_ID at %ld in %@",
                               (long)i, cls]);
                break;
            }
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
    [row setProperty:@"BatteryCycleTimeSettings" forKey:@"bundle"];
    [row setProperty:@"BatteryCycleTimeSettingsController" forKey:@"detail"];
    [row setProperty:@YES forKey:@"isController"];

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
        BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTSettings v4 loaded pid=%d bundle=%@",
                       getpid(), [[NSBundle mainBundle] bundleIdentifier] ?: @"-"]);
    }
}
