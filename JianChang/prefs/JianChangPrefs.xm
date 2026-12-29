#import <Preferences/Preferences.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreFoundation/CFPreferences.h>

@interface JianChangListController : PSListController
- (void)resetDefaults:(id)sender;
@end

@implementation JianChangListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// 恢复默认：清 cfprefsd 域 + 清真实 plist 文件，防止清缓存/杀 cfprefsd 后旧值复活
- (void)resetDefaults:(id)sender {
    CFStringRef domain = CFSTR("com.local.jianchang");
    NSArray<NSString *> *keys = @[@"JCEnabled", @"JCIdleArm", @"JCMergeLayout", @"JCLog"];
    for (NSString *key in keys) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, domain);
    }
    CFPreferencesAppSynchronize(domain);

    NSArray<NSString *> *paths = @[
        @"/var/jb/Library/Preferences/com.local.jianchang.plist",
        @"/var/containers/Bundle/Application/.jbroot-68F6BD9E326342AE/Library/Preferences/com.local.jianchang.plist"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        NSMutableDictionary *dict = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
        if (dict == nil) continue;
        [dict removeObjectsForKeys:keys];
        if (dict.count == 0) {
            [fm removeItemAtPath:path error:nil];
        } else {
            [dict writeToFile:path atomically:YES];
        }
    }
    [self reloadSpecifiers];
}
@end
