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

- (void)showResult:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    CFPreferencesAppSynchronize(domain);
    id result=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCWarmResult"),domain));
    NSString *msg=[result isKindOfClass:[NSString class]]?result:@"暂无记录。请开启注销后拉起一次，再注销并解锁。";
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"上次预热" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)resetDefaults:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    for(NSString *key in @[@"JCEnabled",@"JCWarmOnce",@"JCWait",@"JCLog",@"JCWarmResult",@"JCQuiet",@"JCEarly",@"JCInitOnce",@"JCRelay",@"JCOffer",@"JCIdleArm",@"JCMergeLayout"])
        CFPreferencesSetAppValue((__bridge CFStringRef)key,NULL,domain);
    CFPreferencesAppSynchronize(domain);
    [self reloadSpecifiers];
}
@end
