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
- (void)requestDesktopWakeOnce:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    CFPreferencesAppSynchronize(domain);
    Boolean valid=false;
    BOOL enabled=CFPreferencesGetAppBooleanValue(CFSTR("JCDesktop135"),domain,&valid);
    if(valid&&!enabled){
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"桌面预热已关闭" message:@"请先打开“桌面预热”，再登记下次注销后的唤醒请求。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    CFPreferencesSetAppValue(CFSTR("JCForceOnce136"),kCFBooleanTrue,domain);
    CFPreferencesAppSynchronize(domain);
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"一次性桌面唤醒" message:@"已登记：下次注销后，首次进入空闲桌面时唤醒并收起键盘一次。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)setWeChatPrewarm:(id)sender {
    UISwitch *sw=(UISwitch *)sender;
    CFPreferencesSetAppValue(CFSTR("JCWeChatWarm"),sw.on?kCFBooleanTrue:kCFBooleanFalse,CFSTR("com.local.jianchang"));
    CFPreferencesAppSynchronize(CFSTR("com.local.jianchang"));
}
- (void)resetDefaults:(id)sender {
    CFStringRef domain=CFSTR("com.local.jianchang");
    for(NSString *key in @[@"JCEnabled",@"JCWarmOnce",@"JCBackground143",@"JCGlobal156",@"JCWait",@"JCLog",@"JCWarmResult",@"JCQuiet",@"JCEarly",@"JCInitOnce",@"JCRelay",@"JCOffer",@"JCNotesRelay",@"JCNotesOffer",@"JCNotesTrace120",@"JCIdleArm",@"JCMergeLayout",@"JCForceOnce136"])
        CFPreferencesSetAppValue((__bridge CFStringRef)key,NULL,domain);
    CFPreferencesAppSynchronize(domain);
    [self reloadSpecifiers];
}
@end
