#import <UIKit/UIKit.h>
@interface PSListController : UIViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
- (void)setSpecifier:(id)obj;
- (id)specifier;
@end
@interface KingSnowRoot : PSListController
@property(nonatomic,strong) NSArray *kingRows;
@end
@implementation KingSnowRoot
- (NSArray *)specifiers {
    if (!_kingRows) _kingRows=[self loadSpecifiersFromPlistName:@"Root" target:self];
    return _kingRows;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title=@"SnowBoard";
    if (_kingRows) { _kingRows=nil; [self reloadSpecifiers]; }
}
- (void)openOriginal {
    NSString *reason=nil;
    @try {
        NSURL *here=[NSBundle bundleForClass:KingSnowRoot.class].bundleURL;
        NSURL *url=[[here URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"SnowboardPrefs.bundle" isDirectory:YES];
        NSBundle *bundle=[NSBundle bundleWithURL:url];
        NSError *err=nil;
        if (bundle && (bundle.isLoaded || [bundle loadAndReturnError:&err])) {
            Class c=[bundle classNamed:@"SnowboardprefsRootListController"] ?: bundle.principalClass;
            if ([c isSubclassOfClass:PSListController.class]) {
                PSListController *page=[[c alloc] init];
                if (page && self.navigationController) {
                    if ([page respondsToSelector:@selector(setSpecifier:)] && [self respondsToSelector:@selector(specifier)]) [page setSpecifier:self.specifier];
                    page.title=@"SnowBoard";
                    [self.navigationController pushViewController:page animated:YES];
                    return;
                }
            }
            reason=@"原面板控制器未就绪。";
        } else reason=err ? [NSString stringWithFormat:@"%@ (%@ %ld)\n%@", err.localizedDescription,err.domain,(long)err.code,err.localizedFailureReason ?: @""] : @"未找到 SnowboardPrefs.bundle。";
    } @catch (NSException *e) { reason=e.reason ?: e.name; }
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"原版主题页无法打开" message:reason preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"返回" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)refreshSnow {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.spark.snowboard.refreshAllIcons"), NULL,NULL,true);
}
@end
