/*
 * BXSettingsHook v20
 * Replaces the App whitelist/blocklist pages of Bottom-x with a manual
 * Bundle ID editor: an input field + "Add" button + the list of Bundle IDs
 * already in the set (each removable). No installed-app enumeration.
 *
 * Data lives in the SAME preference keys the tweak reads:
 *   domain com.colorblack.bottomx
 *     UserWhitelist : NSSet / NSArray of bundle ids
 *     UserBlocklist : NSSet / NSArray of bundle ids
 * so adding here immediately takes effect.
 *
 * Injected only into com.apple.Preferences.
 */

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>

static NSString *const kBXSetDomain = @"com.colorblack.bottomx";

static NSString *BXLogPath2(void) {
    return @"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log";
}
static void BXSettingsLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [NSDate date], msg];
    @try {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:BXLogPath2()];
        if (!fh) {
            [[NSFileManager defaultManager] createFileAtPath:BXLogPath2() contents:nil attributes:nil];
            fh = [NSFileHandle fileHandleForWritingAtPath:BXLogPath2()];
        }
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (NSException *e) { /* ignore */ }
}

static NSMutableArray *BXReadIDs(NSString *key) {
    NSDictionary *dict = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXSetDomain];
    id raw = dict[key];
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
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *dict = [[ud persistentDomainForName:kBXSetDomain] mutableCopy];
    if (!dict) dict = [NSMutableDictionary dictionary];
    dict[key] = [NSSet setWithArray:ids];
    [ud setPersistentDomain:dict forName:kBXSetDomain];
    [ud synchronize];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.colorblack.bottomx.settings.changed"),
                                         NULL, NULL, YES);
}

/* Which set does this page edit? Read userInfo.mode from the specifier, with
 * a class-name fallback. */
static NSString *BXSetKey(id controller) {
    NSString *mode = nil;
    @try {
        PSSpecifier *sp = [controller performSelector:@selector(specifier)];
        NSDictionary *ui = [sp performSelector:@selector(userInfo)];
        mode = ui[@"mode"];
    } @catch (NSException *e) { /* ignore */ }
    BXSettingsLog([NSString stringWithFormat:@"BXSettings set key mode=%@", mode ?: @"(nil)"]);
    return [mode isEqualToString:@"blocklist"] ? @"UserBlocklist" : @"UserWhitelist";
}

@interface BXBundleListHook : NSObject
+ (NSArray *)specifiersFor:(id)controller;
+ (void)addCurrentInput:(id)controller;
+ (void)removeBundle:(PSSpecifier *)spec;
@end

@implementation BXBundleListHook

+ (NSArray *)specifiersFor:(id)controller {
    NSString *key = BXSetKey(controller);
    NSMutableArray *specs = [NSMutableArray array];

    PSSpecifier *group1 = [PSSpecifier groupSpecifierWithName:@"手动添加 Bundle ID"];
    [group1 setProperty:@"输入 App 的 Bundle ID（例如 com.tencent.xin），点“添加”后生效；只有加入名单的 App 才会显示在这里。"
                 forKey:@"footerText"];
    [specs addObject:group1];

    PSSpecifier *input = [PSSpecifier preferenceSpecifierNamed:@"Bundle ID"
                                                       target:self
                                                          set:NULL
                                                          get:NULL
                                                       detail:nil
                                                         cell:PSEditTextCell
                                                         edit:nil];
    [input setProperty:@"BXManualBundleIDInput" forKey:@"key"];
    [input setProperty:kBXSetDomain forKey:@"defaults"];
    [input setProperty:@"" forKey:@"default"];
    [input setProperty:@"例如 com.tencent.xin" forKey:@"placeholder"];
    [specs addObject:input];

    PSSpecifier *add = [PSSpecifier preferenceSpecifierNamed:@"添加到名单"
                                                     target:self
                                                        set:NULL
                                                        get:NULL
                                                     detail:nil
                                                       cell:PSButtonCell
                                                       edit:nil];
    [add setProperty:NSStringFromSelector(@selector(addCurrentInput:)) forKey:@"action"];
    [specs addObject:add];

    NSArray *ids = BXReadIDs(key);
    PSSpecifier *group2 = [PSSpecifier groupSpecifierWithName:
                           [NSString stringWithFormat:@"已加入的 Bundle ID（%lu）", (unsigned long)ids.count]];
    [specs addObject:group2];

    for (NSString *bid in ids) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:bid
                                                          target:self
                                                             set:NULL
                                                             get:NULL
                                                          detail:nil
                                                            cell:PSButtonCell
                                                            edit:nil];
        [row setProperty:NSStringFromSelector(@selector(removeBundle:)) forKey:@"action"];
        [row setProperty:bid forKey:@"bxBundleId"];
        [row setProperty:key forKey:@"bxSetKey"];
        [row setProperty:@"轻点移除" forKey:@"subtitle"];
        [specs addObject:row];
    }
    return specs;
}

+ (void)addCurrentInput:(id)controller {
    NSString *key = BXSetKey(controller);
    NSString *bid = [[[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXSetDomain]
                     objectForKey:@"BXManualBundleIDInput"];
    bid = [bid stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (bid.length == 0) {
        BXSettingsLog(@"BXSettings add: empty input");
        return;
    }
    // basic bundle-id sanity: dots, alphanumerics, hyphen, underscore
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
                                @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"] invertedSet];
    if ([bid rangeOfCharacterFromSet:invalid].location != NSNotFound || [bid rangeOfString:@"."].location == NSNotFound) {
        BXSettingsLog([NSString stringWithFormat:@"BXSettings add: invalid id %@", bid]);
        return;
    }
    NSMutableArray *ids = BXReadIDs(key);
    if (![ids containsObject:bid]) [ids addObject:bid];
    BXWriteIDs(key, ids);

    // clear the input field value
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *dict = [[ud persistentDomainForName:kBXSetDomain] mutableCopy];
    if (!dict) dict = [NSMutableDictionary dictionary];
    [dict removeObjectForKey:@"BXManualBundleIDInput"];
    [ud setPersistentDomain:dict forName:kBXSetDomain];
    [ud synchronize];

    BXSettingsLog([NSString stringWithFormat:@"BXSettings add %@ to %@", bid, key]);
    if ([controller respondsToSelector:@selector(reloadSpecifiers)]) {
        [controller performSelector:@selector(reloadSpecifiers)];
    }
}

+ (void)removeBundle:(PSSpecifier *)spec {
    NSString *bid = [spec propertyForKey:@"bxBundleId"];
    NSString *key = [spec propertyForKey:@"bxSetKey"] ?: @"UserWhitelist";
    if (!bid) return;
    NSMutableArray *ids = BXReadIDs(key);
    [ids removeObject:bid];
    BXWriteIDs(key, ids);
    BXSettingsLog([NSString stringWithFormat:@"BXSettings remove %@ from %@", bid, key]);
}
@end

%hook BottomxAppListController

- (NSArray *)specifiers {
    return [BXBundleListHook specifiersFor:self];
}

- (void)viewDidLoad {
    %orig;
    if ([(id)self respondsToSelector:@selector(reloadSpecifiers)]) {
        [(id)self performSelector:@selector(reloadSpecifiers)];
    }
}

%end

%ctor {
    %init;
    BXSettingsLog(@"BXSettingsHook v20 loaded");
}
