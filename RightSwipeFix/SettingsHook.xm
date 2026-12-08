/*
 * BXSettingsHook v23
 *
 * Compiled INTO BXEdgeSwipeBack.dylib (no separate injection filter).
 * Replaces BottomxAppListController's specifiers with a manual Bundle ID
 * editor: a clearly labelled "add" button + only the IDs the user added.
 *
 * v23: v22's add button did not respond - "action" was stored as an NSString
 * where Preferences expects a SEL. Store the SEL itself and also register a
 * no-argument variant. Log the built specifiers so a non-working page is
 * visible in swipeback.log.
 */

#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>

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

static NSString *BXModeFromString(id value) {
    if (![value isKindOfClass:[NSString class]]) return nil;
    NSString *s = (NSString *)value;
    if ([s rangeOfString:@"black"].location != NSNotFound ||
        [s rangeOfString:@"\u9ed1\u540d\u5355"].location != NSNotFound) {
        return @"blocklist";
    }
    if ([s rangeOfString:@"white"].location != NSNotFound ||
        [s rangeOfString:@"\u767d\u540d\u5355"].location != NSNotFound) {
        return @"whitelist";
    }
    return nil;
}

/* Which list is this page editing? v22: userInfo was nil in the field, so
 * also try the link specifier's name and the controller title. */
static NSString *BXKeyForController(id controller) {
    NSString *mode = nil;
    NSString *source = @"none";
    @try {
        PSSpecifier *sp = [controller performSelector:@selector(specifier)];
        mode = BXModeFromString([[sp performSelector:@selector(userInfo)] objectForKey:@"mode"]);
        if (mode) {
            source = @"userInfo";
        } else {
            mode = BXModeFromString([sp performSelector:@selector(name)]);
            if (mode) source = @"specName";
        }
    } @catch (NSException *e) { /* ignore */ }
    if (!mode) {
        @try {
            mode = BXModeFromString([controller performSelector:@selector(title)]);
            if (mode) source = @"title";
        } @catch (NSException *e) { /* ignore */ }
    }
    BXSettingsLog([NSString stringWithFormat:@"page mode=%@ from=%@", mode ?: @"(nil)", source]);
    return [mode isEqualToString:@"blocklist"] ? @"UserBlocklist" : @"UserWhitelist";
}

static NSArray *BXSettingsSpecs(id controller) {
    NSString *key = BXKeyForController(controller);
    NSMutableArray *specs = [NSMutableArray array];

    PSSpecifier *group1 = [PSSpecifier groupSpecifierWithName:@"\u624b\u52a8\u6dfb\u52a0 Bundle ID"];
    [group1 setProperty:@"\u70b9\u201c\u6dfb\u52a0 Bundle ID\u201d\uff0c\u8f93\u5165 App \u7684 Bundle ID \u540e\u70b9\u201c\u6dfb\u52a0\u201d\u3002\u8fd9\u91cc\u53ea\u663e\u793a\u4f60\u624b\u52a8\u52a0\u5165\u7684 ID\u3002"
                 forKey:@"footerText"];
    [specs addObject:group1];

    /* v22: explicit button instead of an ambiguous edit/search-looking cell. */
    SEL addSel = NSSelectorFromString(@"bxPromptAdd:");
    PSSpecifier *add = [PSSpecifier preferenceSpecifierNamed:@"\u6dfb\u52a0 Bundle ID"
                                                     target:controller
                                                        set:NULL
                                                        get:NULL
                                                     detail:nil
                                                       cell:PSButtonCell
                                                       edit:nil];
    /* v23: PSSpecifier's "action" must be a SEL, not an NSString. v22 stored
     * a string so the row was visible but tapping it did nothing. */
    [add setProperty:addSel forKey:@"action"];
    [specs addObject:add];

    NSArray *ids = BXReadIDs(key);
    PSSpecifier *group2 = [PSSpecifier groupSpecifierWithName:
                           [NSString stringWithFormat:@"\u5df2\u52a0\u5165\u7684 Bundle ID\uff08%lu\uff09",
                                                      (unsigned long)ids.count]];
    [group2 setProperty:@"\u8f7b\u70b9\u4e0b\u9762\u7684\u6761\u76ee\u5373\u53ef\u79fb\u9664\u3002"
                 forKey:@"footerText"];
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
        [row setProperty:removeSel forKey:@"action"];
        [row setProperty:bid forKey:@"bxBundleId"];
        [row setProperty:key forKey:@"bxSetKey"];
        [specs addObject:row];
    }
    BXSettingsLog([NSString stringWithFormat:
                   @"specs built key=%@ count=%lu add=%@ remove=%@",
                   key, (unsigned long)ids.count + 3,
                   NSStringFromSelector(addSel), NSStringFromSelector(removeSel)]);
    return specs;
}

static void BXAddManualID(NSString *key, NSString *bid, id controller) {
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
    BXSettingsLog([NSString stringWithFormat:@"add %@ to %@", bid, key]);
    if ([controller respondsToSelector:@selector(reloadSpecifiers)]) {
        [controller performSelector:@selector(reloadSpecifiers)];
    }
}

/* v22: explicit alert-based add flow. BXManualIDPrompt is an ASCII marker
 * kept in the binary so CI can verify this code was compiled in. */
static void BXPromptAdd(id controller, PSSpecifier *unused) {
    (void)unused;
    NSString *key = BXKeyForController(controller);
    BXSettingsLog(@"BXManualIDPrompt open");
    NSString *title = @"\u6dfb\u52a0 Bundle ID";
    NSString *message = @"\u8f93\u5165 App \u7684 Bundle ID\uff08\u4f8b\u5982 com.tencent.xin\uff09\uff0c\u70b9\u201c\u6dfb\u52a0\u201d\u4fdd\u5b58\u3002";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title
                                                                message:message
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"com.tencent.xin";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.keyboardType = UIKeyboardTypeASCIICapable;
        tf.returnKeyType = UIReturnKeyDone;
    }];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"\u53d6\u6d88"
                                                     style:UIAlertActionStyleCancel
                                                   handler:nil];
    UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"\u6dfb\u52a0"
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *action) {
        NSString *bid = [[ac.textFields firstObject] text] ?: @"";
        BXAddManualID(key, bid, controller);
    }];
    [ac addAction:cancel];
    [ac addAction:confirm];
    [controller presentViewController:ac animated:YES completion:nil];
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

    IMP promptIMP = imp_implementationWithBlock(^void(id me, id spec) {
        BXPromptAdd(me, spec);
    });
    class_addMethod(c, NSSelectorFromString(@"bxPromptAdd:"), promptIMP, "v@:@");
    /* Preferences may invoke the action with no argument on some iOS builds. */
    IMP prompt0IMP = imp_implementationWithBlock(^void(id me) {
        BXPromptAdd(me, nil);
    });
    class_addMethod(c, NSSelectorFromString(@"bxPromptAdd"), prompt0IMP, "v@:");

    IMP removeIMP = imp_implementationWithBlock(^void(id me, id spec) {
        BXRemoveBundle(me, spec);
    });
    class_addMethod(c, NSSelectorFromString(@"bxRemoveBundle:"), removeIMP, "v@:@");

    IMP specsIMP = imp_implementationWithBlock(^NSArray *(id me) {
        return BXSettingsSpecs(me);
    });
    method_setImplementation(specMethod, specsIMP);

    installed = YES;
    BXSettingsLog(@"hook installed on BottomxAppListController v23");
    return YES;
}
