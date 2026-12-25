#import <UIKit/UIKit.h>

static NSArray<NSString *> *MKLogDirs(void) {
    return @[@"/var/mobile/Library/Preferences",
             @"/var/tmp",
             @"/var/jb/var/tmp",
             @"/var/jb/tmp"];
}

static NSString *MKReadNewestText(NSString *name) {
    NSString *best = nil;
    NSTimeInterval bestMtime = 0;
    for (NSString *dir in MKLogDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if (!attrs) continue;
        NSDate *mtime = attrs[NSFileModificationDate];
        if (!mtime) continue;
        if (best && [mtime timeIntervalSince1970] <= bestMtime) continue;
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        if (!text.length) continue;
        best = text;
        bestMtime = [mtime timeIntervalSince1970];
    }
    return best ?: @"";
}

@interface MKLogController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation MKLogController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"MemKeeper 日志";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];

    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.textContainerInset = UIEdgeInsetsMake(12, 12, 12, 12);
    tv.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    self.textView = tv;
    [self.view addSubview:tv];
    tv.frame = self.view.bounds;

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                                                          target:self
                                                                                          action:@selector(reloadLog)];
    [self reloadLog];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                  target:self
                                                selector:@selector(timerFired:)
                                                userInfo:nil
                                                 repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}

- (void)timerFired:(NSTimer *)timer {
    (void)timer;
    [self reloadLog];
}

- (void)reloadLog {
    NSString *tweakLog = MKReadNewestText(@"com.15set.memkeeper.tweak.log");
    NSString *daemonLog = MKReadNewestText(@"com.15set.memkeeper.daemon.log");
    NSString *status = [NSString stringWithContentsOfFile:@"/var/mobile/Library/Preferences/com.15set.memkeeper.status.plist"
                                                encoding:NSUTF8StringEncoding
                                                   error:NULL];
    (void)status;

    NSMutableString *out = [NSMutableString string];
    [out appendString:@"===== 守护进程日志（memkeeperd，最近 70 行）=====\n"];
    [out appendString:daemonLog.length ? daemonLog : @"（还没有日志：守护进程未运行或无法写文件）\n"];
    [out appendString:@"\n===== SpringBoard 插件日志 =====\n"];
    [out appendString:tweakLog.length ? tweakLog : @"（还没有日志：SpringBoard 未加载插件，或尚未注销）\n"];
    self.textView.text = out;
}

@end
