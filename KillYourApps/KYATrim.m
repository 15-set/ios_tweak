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
#import <mach/mach.h>
static uint64_t footprint(void) {
    task_vm_info_data_t v={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&v,&n)!=KERN_SUCCESS || n<TASK_VM_INFO_REV1_COUNT) return 65535;
    return MIN((uint64_t)65535,v.phys_footprint/131072);
}
static void report(int channel,uint64_t data) {
    char name[80]; int token;
    snprintf(name,sizeof(name),"com.king.killyourapps.diag47.%d.%d",(int)bit,channel);
    if (notify_register_check(name,&token)!=NOTIFY_STATUS_OK) return;
    if (notify_set_state(token,data)==NOTIFY_STATUS_OK) notify_post(name);
    notify_cancel(token);
}
static void onBackground(void) {
    unsigned int stamp=++epoch;
    double start=clockSec();
    if (!optedIn()) { report(1,1); return; }
    if (busy || retired || !eligible(start,activeAt,warningAt,retryAt)) {
        report(1,busy?2:retired?3:(!activeAt || start-activeAt<20)?4:(!warningAt || start<warningAt || start-warningAt>120)?5:6); return;
    }
    report(1,0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,1500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if (stamp!=epoch || clockSec()-start>2.5 || UIApplication.sharedApplication.applicationState!=UIApplicationStateBackground) { report(2,stamp!=epoch?7:8); return; }
        if (NSProcessInfo.processInfo.thermalState>=NSProcessInfoThermalStateSerious) { report(2,9); return; }
        busy=YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND,0),^{
            typedef size_t (*Relieve)(malloc_zone_t *,size_t);
            Relieve fn=(Relieve)dlsym(RTLD_DEFAULT,"malloc_zone_pressure_relief");
            uint64_t before=footprint();
            if (fn && optedIn() && stamp==epoch && clockSec()-start<=2.5) {
                double t=clockSec();
                size_t bytes=fn(malloc_default_zone(),4*1024*1024);
                double ms=(clockSec()-t)*1000;
                uint64_t after=footprint();
                uint64_t elapsed=ms>=655.35?65535:(uint64_t)(ms*100+0.5);
                uint64_t amount=MIN((uint64_t)65535,bytes/1024);
                report(3,(before<<48)|(after<<32)|(amount<<16)|elapsed);
                os_log(OS_LOG_DEFAULT,"KYA47 allocator bytes=%{public}zu elapsed_ms=%{public}.2f",bytes,ms);
                dispatch_async(dispatch_get_main_queue(),^{
                    busy=NO;
                    retryAt=clockSec()+600;
                    if (ms>=8 || stamp!=epoch) retired=YES;
                });
            } else {
                report(2,!fn?10:stamp!=epoch?7:!optedIn()?1:8);
                dispatch_async(dispatch_get_main_queue(),^{busy=NO;});
            }
        });
    });
}
__attribute__((constructor)) static void setup(void) {
    @autoreleasepool {
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=15) return;
        NSString *bid=NSBundle.mainBundle.bundleIdentifier;
        if ([bid isEqualToString:@"com.ss.iphone.ugc.aweme.lite"]) bit=1;
        else if ([bid isEqualToString:@"com.tencent.mqq"]) bit=2;
        else return;
        if (notify_register_check("com.king.killyourapps.trim46",&config)!=NOTIFY_STATUS_OK) { report(0,2); return; }
        report(0,optedIn()?1:0);
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; activeAt=clockSec(); }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ warningAt=clockSec(); }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ onBackground(); }];
    }
}
