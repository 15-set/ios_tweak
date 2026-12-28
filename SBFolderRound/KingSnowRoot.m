#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>
// Use the inherited Preferences ivar, shared by grouping, reload and lookup.
@interface PSListController : UIViewController {
    NSMutableArray *_specifiers;
}
- (NSMutableArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (UITableView *)tableView;
- (void)setSpecifier:(id)obj;
- (id)specifier;
@end
@interface KingSnowRoot : PSListController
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
- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        @try {
            _specifiers=[self loadSpecifiersFromPlistName:@"Root" target:self];
            ksLog([NSString stringWithFormat:@"panelfix3 specifiers loaded count=%lu nil=%d",(unsigned long)_specifiers.count,_specifiers==nil]);
        } @catch (NSException *e) {
            ksLog([NSString stringWithFormat:@"panelfix3 specifiers exception=%@ reason=%@",e.name,e.reason ?: @"-"]);
            @throw;
        }
    }
    return _specifiers;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    @try {
        UITableView *table=[self respondsToSelector:@selector(tableView)] ? self.tableView : nil;
        if (!table && [self.view isKindOfClass:UITableView.class]) table=(UITableView *)self.view;
        NSInteger sections=table.numberOfSections, rows=0;
        for (NSInteger i=0;i<sections;i++) rows+=[table numberOfRowsInSection:i];
        ksLog([NSString stringWithFormat:@"panelfix3 appeared specs=%lu table=%d sections=%ld rows=%ld visible=%lu window=%d hidden=%d height=%.0f", (unsigned long)_specifiers.count, table!=nil, (long)sections, (long)rows, (unsigned long)table.visibleCells.count, table.window!=nil, table.hidden, table.bounds.size.height]);
    } @catch (NSException *e) {
        ksLog([NSString stringWithFormat:@"panelfix3 table exception=%@",e.name]);
    }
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
