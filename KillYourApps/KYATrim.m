#import <UIKit/UIKit.h>
#import <notify.h>
#import <malloc/malloc.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <stdatomic.h>
#import <os/log.h>
#import <time.h>

static atomic_uint epoch;
static double activeAt, warningAt, retryAt;
static BOOL busy, retired;
static NSString *bundleID;
static int slot, configToken=-1;
static double clockSec(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC)/1e9; }
static uint32_t bundleHash(NSString *s) {
    uint32_t h=2166136261u;
    for (NSUInteger i=0;i<s.length;i++) { unichar c=[s characterAtIndex:i]; h=(h^((c>>8)&255))*16777619u; h=(h^(c&255))*16777619u; }
    return h;
}
static NSString *configName(void) { return [NSString stringWithFormat:@"com.king.killyourapps.trim.enabled.%08x",bundleHash(bundleID)]; }
static BOOL optedIn(void);
static void report(int channel,uint64_t data) {
    char name[160]; int token;
    snprintf(name,sizeof(name),"com.king.killyourapps.trimdiag.%d.%d",slot,channel);
    if (notify_register_check(name,&token)!=NOTIFY_STATUS_OK) return;
    if (notify_set_state(token,data)==NOTIFY_STATUS_OK) notify_post(name);
    notify_cancel(token);
}
static void logLine(NSString *fmt, ...) {
    va_list args; va_start(args,fmt);
    NSString *msg=[[NSString alloc] initWithFormat:fmt arguments:args]; va_end(args);
    int channel=1; uint64_t code=0;
    if ([msg containsString:@"已执行"]) return;
    else if ([msg containsString:@"进入后台 跳过"]) {
        channel=1;
        if ([msg containsString:@"未选择"]) code=1;
        else if ([msg containsString:@"整理中"]) code=2;
        else if ([msg containsString:@"停用"]) code=3;
        else if ([msg containsString:@"前台不足"]) code=4;
        else if ([msg containsString:@"内存警告"]) code=5;
        else if ([msg containsString:@"冷却"]) code=6;
    } else if ([msg containsString:@"跳过"]) {
        channel=2;
        if ([msg containsString:@"后台执行窗口"]) code=8;
        else if ([msg containsString:@"过热"]) code=9;
        else code=10;
    } else if ([msg containsString:@"模块已加载"]) { channel=0; code=optedIn()?1:0; }
    report(channel,code);
}
static BOOL optedIn(void) {
    if (configToken<0) return NO;
    uint64_t state=0;
    return notify_get_state(configToken,&state)==NOTIFY_STATUS_OK && state==1;
}
static BOOL eligible(double now) {
    return activeAt>0 && now-activeAt>=20 && warningAt>0 && now>=warningAt && now-warningAt<=120 && now>=retryAt;
}
static uint64_t footprint(void) {
    task_vm_info_data_t v={0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&v,&n)!=KERN_SUCCESS || n<TASK_VM_INFO_REV1_COUNT) return 65535;
    return MIN((uint64_t)65535,v.phys_footprint/131072);
}
static void onBackground(void) {
    unsigned int stamp=++epoch; double start=clockSec();
    if (!optedIn()) { logLine(@"%@ 进入后台 跳过：未选择",bundleID); return; }
    if (busy || retired || !eligible(start)) {
        NSString *r=busy?@"整理中":retired?@"本进程已停用":(!activeAt || start-activeAt<20)?@"前台不足20秒":(!warningAt || start<warningAt || start-warningAt>120)?@"近120秒无内存警告":@"10分钟冷却中";
        logLine(@"%@ 进入后台 跳过：%@",bundleID,r); return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,1500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if (stamp!=epoch || clockSec()-start>2.5 || UIApplication.sharedApplication.applicationState!=UIApplicationStateBackground) { logLine(@"%@ 跳过：错过后台执行窗口",bundleID); return; }
        if (NSProcessInfo.processInfo.thermalState>=NSProcessInfoThermalStateSerious) { logLine(@"%@ 跳过：设备过热",bundleID); return; }
        busy=YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND,0),^{
            typedef size_t (*Relieve)(malloc_zone_t *,size_t);
            Relieve fn=(Relieve)dlsym(RTLD_DEFAULT,"malloc_zone_pressure_relief");
            uint64_t before=footprint();
            if (fn && optedIn() && stamp==epoch && clockSec()-start<=2.5) {
                double t=clockSec(); size_t bytes=fn(malloc_default_zone(),4*1024*1024); double ms=(clockSec()-t)*1000; uint64_t after=footprint();
                double t=clockSec(); size_t bytes=fn(malloc_default_zone(),4*1024*1024); double ms=(clockSec()-t)*1000; uint64_t after=footprint();
                uint64_t elapsed=ms>=655.35?65535:(uint64_t)(ms*100+0.5);
                uint64_t amount=MIN((uint64_t)65535,bytes/1024);
                report(3,(before<<48)|(after<<32)|(amount<<16)|elapsed);
                os_log(OS_LOG_DEFAULT,"KYA49 allocator %{public}@ bytes=%{public}zu elapsed_ms=%{public}.2f",bundleID,bytes,ms);
                dispatch_async(dispatch_get_main_queue(),^{ busy=NO; retryAt=clockSec()+600; if (ms>=8 || stamp!=epoch) retired=YES; });
            } else { logLine(@"%@ 跳过：接口不可用或状态已变化",bundleID); dispatch_async(dispatch_get_main_queue(),^{busy=NO;}); }
        });
    });
}
__attribute__((constructor)) static void setup(void) {
    @autoreleasepool {
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=15) return;
        bundleID=NSBundle.mainBundle.bundleIdentifier;
        if (!bundleID.length) return;
        if (notify_register_check(configName().UTF8String,&configToken)!=NOTIFY_STATUS_OK) return;
        if (!optedIn()) return;
        slot=(int)(bundleHash(bundleID)%65520)+1;
        logLine(@"%@ 模块已加载：开",bundleID);
        NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; activeAt=clockSec(); }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ ++epoch; }];
        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ warningAt=clockSec(); }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n){ onBackground(); }];
    }
}
