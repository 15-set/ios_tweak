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
    NSString *msg=[result isKindOfClass:[NSString class]]?result:@"暂无记录。请开启「注销后桌面唤醒」，注销并解锁停在桌面后，再打开微信/豆包/抖音极速版，模块会自动尝试预热。";
    NSArray *parts=[msg componentsSeparatedByString:@"\n—— 详情 ——\n"];
    NSString *detail=parts.count==2?parts.lastObject:nil;
    NSString *summary=detail?parts.firstObject:msg;
    id trace=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("JCNotesTrace120"),domain));
    if([trace isKindOfClass:NSString.class] && [trace length] && [msg containsString:@"备忘录"]) summary=[summary stringByAppendingFormat:@"\n\n%@",trace];
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"上次预热" message:summary preferredStyle:UIAlertControllerStyleAlert];
    if(detail.length){
        __weak JianChangListController *owner=self;
        [alert addAction:[UIAlertAction actionWithTitle:@"查看详情" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
            void (^show)(void)=^{
                JianChangListController *vc=owner;
                if(!vc.viewIfLoaded.window || vc.presentedViewController)return;
                UIAlertController *info=[UIAlertController alertControllerWithTitle:@"预热详情" message:detail preferredStyle:UIAlertControllerStyleAlert];
                [info addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                [vc presentViewController:info animated:YES completion:nil];
            };
            UIViewController *current=owner.presentedViewController;
            if([current isKindOfClass:UIAlertController.class])[current dismissViewControllerAnimated:YES completion:show];
            else show();
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)resetDefaults:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    for(NSString *key in @[@"JCLogoutDeskWake",@"JCEnabled",@"JCWarmOnce",@"JCBackground143",@"JCGlobal156",@"JCWait",@"JCLog",@"JCWarmResult",@"JCQuiet",@"JCEarly",@"JCInitOnce",@"JCRelay",@"JCOffer",@"JCNotesRelay",@"JCNotesOffer",@"JCNotesTrace120",@"JCIdleArm",@"JCMergeLayout"])
        CFPreferencesSetAppValue((__bridge CFStringRef)key,NULL,domain);
    CFPreferencesAppSynchronize(domain);
    [self reloadSpecifiers];
}
@end
