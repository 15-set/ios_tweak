/*
 * BXSettingsHook v21
 *
 * Compiled INTO BXEdgeSwipeBack.dylib (no separate injection filter).
 * Replaces BottomxAppListController's specifiers with a manual Bundle ID
 * editor: input field + Add button + only the IDs the user added.
 *
 * Why merged: the separate dylib was not reliably injected into Preferences.
 * The main gesture dylib is always loaded, so the hook is installed from there
 * with a short poll until the Settings preference bundle registers the class.
 */

#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#include <dlfcn.h>

static NSString *const kBXSetDomain = @"com.colorblack.bottomx";

@interface NSObject (BXSettingsConvenience)
- (id)specifier;
- (NSDictionary *)userInfo;
- (void)reloadSpecifiers;
@end

static NSString *BXSettingsLogPath(void) {
    return @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log";
}

static void BXSettingsLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ [settings] %@\n", [NSDate date], msg];
    @try {
        NSString *path = BXSettingsLogPath();
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:path];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { /* ignore */ }
}

static NSMutableDictionary *BXSettingsDomain(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXSetDomain];
    return d ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static void BXSettingsSaveDomain(NSMutableDictionary *dict) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setPersistentDomain:dict forName:kBXSetDomain];
    [ud synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

static NSMutableArray *BXReadIDs(NSString *key) {
    id raw = BXSettingsDomain()[key];
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        [out addObjectsFromArray:(NSArray *)raw];
    } else if ([raw isKindOfClass:[NSSet class]]) {
        [out addObjectsFromArray:[(NSSet *)raw allObjects]];
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXWriteIDs(NSString *key, NSArray *ids) {
    NSMutableDictionary *dict = BXSettingsDomain();
    dict[key] = [NSSet setWithArray:ids];
    BXSettingsSaveDomain(dict);
}

static NSString *BXKeyForController(id controller) {
    NSString *mode = nil;
    @try {
        PSSpecifier *sp = [controller performSelector:@selector(specifier)];
        mode = [[sp performSelector:@selector(userInfo)] objectForKey:@"mode"];
    } @catch (NSException *e) { /* ignore */ }
    BXSettingsLog([NSString stringWithFormat:@"page mode=%@", mode ?: @"(nil)"]);
    return [mode isEqualToString:@"blocklist"] ? @"UserBlocklist" : @"UserWhitelist";
}

static NSArray *BXSettingsSpecs(id controller) {
    NSString *key = BXKeyForController(controller);
    NSMutableArray *specs = [NSMutableArray array];

    PSSpecifier *group1 = [PSSpecifier groupSpecifierWithName:@"手动添加 Bundle ID"];
    [group1 setProperty:@"输入 App 的 Bundle ID（例如 com.tencent.xin），点“添加到名单”后生效。这里只显示你手动加入的 ID，不列出系统已安装 App。"
                 forKey:@"footerText"];
    [specs addObject:group1];

    SEL setSel = @selector(setPreferenceValue:specifier:);
    SEL getSel = @selector(readPreferenceValue:);
    PSSpecifier *input = [PSSpecifier preferenceSpecifierNamed:@"Bundle ID"
                                                       target:controller
                                                          set:setSel
                                                          get:getSel
                                                       detail:nil
                                                         cell:PSEditTextCell
                                                         edit:nil];
    [input setProperty:@"BXManualBundleIDInput" forKey:@"key"];
    [input setProperty:kBXSetDomain forKey:@"defaults"];
    [input setProperty:@"" forKey:@"default"];
    [input setProperty:@"例如 com.tencent.xin" forKey:@"placeholder"];
    [specs addObject:input];

    SEL addSel = NSSelectorFromString(@"bxAddManualID:");
    PSSpecifier *add = [PSSpecifier preferenceSpecifierNamed:@"添加到名单"
                                                     target:controller
                                                        set:NULL
                                                        get:NULL
                                                     detail:nil
                                                       cell:PSButtonCell
                                                       edit:nil];
    [add setProperty:NSStringFromSelector(addSel) forKey:@"action"];
    [specs addObject:add];

    NSArray *ids = BXReadIDs(key);
    PSSpecifier *group2 = [PSSpecifier groupSpecifierWithName:
                           [NSString stringWithFormat:@"已加入的 Bundle ID（%lu）", (unsigned long)ids.count]];
    [group2 setProperty:@"轻点下面的条目即可移除。" forKey:@"footerText"];
    [specs addObject:group2];

    SEL removeSel = NSSelectorFromString(@"bxRemoveBundle:");
    for (NSString *bid in ids) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:bid
                                                          target:controller
                                                             set:NULL
                                                             get:NULL
                                                          detail:nil
                                                            cell:PSButtonCell
                                                            edit:nil];
        [row setProperty:NSStringFromSelector(removeSel) forKey:@"action"];
        [row setProperty:bid forKey:@"bxBundleId"];
        [row setProperty:key forKey:@"bxSetKey"];
        [specs addObject:row];
    }
    return specs;
}

static void BXAddManualID(id controller, PSSpecifier *unused) {
    (void)unused;
    NSString *key = BXKeyForController(controller);
    NSString *bid = BXSettingsDomain()[@"BXManualBundleIDInput"];
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) {
        BXSettingsLog(@"add: empty input");
        return;
    }
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
                                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"] invertedSet];
    if ([bid rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        [bid rangeOfString:@"."].location == NSNotFound) {
        BXSettingsLog([NSString stringWithFormat:@"add: invalid id %@", bid]);
        return;
    }
    NSMutableArray *ids = BXReadIDs(key);
    if (![ids containsObject:bid]) [ids addObject:bid];
    BXWriteIDs(key, ids);

    NSMutableDictionary *dict = BXSettingsDomain();
    [dict removeObjectForKey:@"BXManualBundleIDInput"];
    BXSettingsSaveDomain(dict);

    BXSettingsLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    if ([controller respondsToSelector:@selector(reloadSpecifiers)]) {
        [controller performSelector:@selector(reloadSpecifiers)];
    }
}

static void BXRemoveBundle(id controller, PSSpecifier *spec) {
    NSString *bid = [spec propertyForKey:@"bxBundleId"];
    NSString *key = [spec propertyForKey:@"bxSetKey"] ?: BXKeyForController(controller);
    if (!bid) return;
    NSMutableArray *ids = BXReadIDs(key);
    [ids removeObject:bid];
    BXWriteIDs(key, ids);
    BXSettingsLog([NSString stringWithFormat:@"remove %@ from %@", bid, key]);
    if ([controller respondsToSelector:@selector(reloadSpecifiers)]) {
        [controller performSelector:@selector(reloadSpecifiers)];
    }
}

BOOL BXInstallSettingsHook(void) {
    static BOOL installed = NO;
    if (installed) return YES;
    Class c = objc_getClass("BottomxAppListController");
    if (!c) return NO;

    Method specMethod = class_getInstanceMethod(c, @selector(specifiers));
    if (!specMethod) return NO;

    IMP addIMP = imp_implementationWithBlock(^void(id me, id spec) {
        BXAddManualID(me, spec);
    });
    class_addMethod(c, NSSelectorFromString(@"bxAddManualID:"), addIMP, "v@:@");

    IMP removeIMP = imp_implementationWithBlock(^void(id me, id spec) {
        BXRemoveBundle(me, spec);
    });
    class_addMethod(c, NSSelectorFromString(@"bxRemoveBundle:"), removeIMP, "v@:@");

    IMP specsIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXSettingsSpecs(me);
    });
    method_setImplementation(specMethod, specsIMP);

    installed = YES;
    BXSettingsLog(@"hook installed on BottomxAppListController");
    return YES;
}
