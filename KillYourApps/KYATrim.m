#import <UIKit/UIKit.h>
#import <notify.h>
#import <malloc/malloc.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <os/log.h>
#import <time.h>

static atomic_uint epoch;
static int config;
static uint64_t bit;
static double activeAt, warningAt, retryAt;
static BOOL busy, retired;
static double clockSec(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC)/1e9; }
static BOOL optedIn(void) {
    uint64_t state=0;
    return notify_get_state(config,&state)==NOTIFY_STATUS_OK && (state & bit)!=0;
}
static BOOL eligible(double now,double active,double warning,double retry) {
    return active>0 && now-active>=20 && warning>0 && now>=warning && now-warning<=120 && now>=retry;
}
static void onBackground(void) {
    unsigned int stamp=++epoch;
    double start=clockSec();
    if (busy || retired || !eligible(start,activeAt,warningAt,retryAt)) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,1500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if (stamp!=epoch || clockSec()-start>2.5 || UIApplication.sharedApplication.applicationState!=UIApplicationStateBackground) return;
        if (NSProcessInfo.processInfo.thermalState>=NSProcessInfoThermalStateSerious) return;
        busy=YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND,0),^{
            typedef size_t (*Relieve)(malloc_zone_t *,size_t);
            Relieve fn=(Relieve)dlsym(RTLD_DEFAULT,"malloc_zone_pressure_relief");
            double t=clockSec();
            if (fn && optedIn() && stamp==epoch && clockSec()-start<=2.5) {
                size_t bytes=fn(malloc_default_zone(),4*1024*1024);
                double ms=(clockSec()-t)*1000;
                os_log(OS_LOG_DEFAULT,"KYA46 allocator bytes=%{public}zu elapsed_ms=%{public}.2f",bytes,ms);
                dispatch_async(dispatch_get_main_queue(),^{
                    busy=NO;
                    retryAt=clockSec()+600;
                    if (ms>=8 || stamp!=epoch) retired=YES;
                });
            } else dispatch_async(dispatch_get_main_queue(),^{busy=NO;});
        });
    });
}
__attribute__((constructor)) static void setup(void) {
    @autoreleasepool {
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=15) return;
        NSString *bid=NSBundle.mainBundle.bundleIdentifier;
        if ([bid isEqualToString:@"com.taobao.taobao4iphone"]) bit=1;
        else if ([bid isEqualToString:@"com.360buy.jdmobile"]) bit=2;
        else return;
        if (notify_register_check("com.king.killyourapps.trim46",&config)!=NOTIFY_STATUS_OK) return;
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; activeAt=clockSec(); }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ warningAt=clockSec(); }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ onBackground(); }];
    }
}
