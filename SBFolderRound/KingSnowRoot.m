#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>
@interface PSListController : UIViewController
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
- (void)setSpecifier:(id)obj;
- (id)specifier;
@end
@interface KingSnowRoot : PSListController
@property(nonatomic,strong) NSArray *kingRows;
@end
static void ksLog(NSString *message) {
    @try {
        const char *paths[] = {"/var/mobile/Library/Logs/SBFolderRound.log", "/var/jb/var/mobile/Library/Logs/SBFolderRound.log"};
        for (int i=0; i<2; i++) {
            FILE *f=fopen(paths[i],"a");
            if (f) { fprintf(f,"SFRPREF %s\n",message.UTF8String ?: "(null)"); fclose(f); }
        }
    } @catch (NSException *e) {}
}
@implementation KingSnowRoot
- (NSArray *)specifiers {
    static NSUInteger calls=0;
    if (++calls<=12) {
        NSBundle *b=[NSBundle bundleForClass:KingSnowRoot.class];
        ksLog([NSString stringWithFormat:@"specifiers begin call=%lu bundle=%@ root=%@ rootExists=%d",(unsigned long)calls,b.bundleURL.path,b.resourcePath,[b pathForResource:@"Root" ofType:@"plist"]!=nil]);
    }
    if (!_kingRows) {
        @try {
            _kingRows=[self loadSpecifiersFromPlistName:@"Root" target:self];
            if (calls<=12) ksLog([NSString stringWithFormat:@"specifiers loaded count=%lu nil=%d",(unsigned long)_kingRows.count,_kingRows==nil]);
        } @catch (NSException *e) {
            if (calls<=12) ksLog([NSString stringWithFormat:@"specifiers exception=%@ reason=%@",e.name,e.reason ?: @"-"]);
            @throw;
        }
    }
    return _kingRows;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.title=@"SnowBoard";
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
