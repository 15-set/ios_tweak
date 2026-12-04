#import "LPHIDEvent.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <mach/mach_time.h>

// Private IOKit types are declared locally instead of importing private SDK
// headers. On arm64 (__LP64__) IOHIDFloat is double — declaring it as float
// would shift every later argument and break the ABI.
typedef struct __IOHIDEvent *LPHIDEventRef;
typedef struct __IOHIDEventSystemClient *LPHIDEventSystemClientRef;
typedef double LPHIDFloat;

typedef LPHIDEventRef (*LPCreateDigitizerFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                              uint32_t, uint32_t, LPHIDFloat, LPHIDFloat, LPHIDFloat,
                                              LPHIDFloat, LPHIDFloat, Boolean, Boolean, uint32_t);
typedef LPHIDEventRef (*LPCreateFingerFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                           LPHIDFloat, LPHIDFloat, LPHIDFloat, LPHIDFloat, LPHIDFloat,
                                           Boolean, Boolean, uint32_t);
typedef void (*LPSetFloatFn)(LPHIDEventRef, uint32_t, LPHIDFloat);
typedef void (*LPSetIntegerFn)(LPHIDEventRef, uint32_t, int);
typedef void (*LPAppendFn)(LPHIDEventRef, LPHIDEventRef);
typedef void (*LPSetSenderIDFn)(LPHIDEventRef, uint64_t);
typedef uint64_t (*LPGetSenderIDFn)(LPHIDEventRef);
typedef uint32_t (*LPGetTypeFn)(LPHIDEventRef);
typedef LPHIDEventSystemClientRef (*LPCreateClientFn)(CFAllocatorRef);
typedef void (*LPDispatchFn)(LPHIDEventSystemClientRef, LPHIDEventRef);
typedef void (*LPRegisterCallbackFn)(LPHIDEventSystemClientRef,
                                     void (*)(void *, void *, void *, LPHIDEventRef), void *, void *);
typedef void (*LPScheduleFn)(LPHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*LPUnregisterFn)(LPHIDEventSystemClientRef);
typedef void (*LPUnscheduleFn)(LPHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);

static LPCreateDigitizerFn gCreateDigitizer;
static LPCreateFingerFn gCreateFinger;
static LPSetFloatFn gSetFloat;
static LPSetIntegerFn gSetInteger;
static LPAppendFn gAppend;
static LPSetSenderIDFn gSetSenderID;
static LPGetSenderIDFn gGetSenderID;
static LPGetTypeFn gGetType;
static LPCreateClientFn gCreateClient;
static LPDispatchFn gDispatch;
static LPRegisterCallbackFn gRegisterCallback;
static LPScheduleFn gSchedule;
static LPUnregisterFn gUnregister;
static LPUnscheduleFn gUnschedule;

static const uint32_t kLPDigitizerEventType = 11; // kIOHIDEventTypeDigitizer

#define LPRES(symbol, variable, type) do { variable = (type)dlsym(RTLD_DEFAULT, symbol); } while (0)

static void LPEnsureSymbols(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LPRES("IOHIDEventCreateDigitizerEvent", gCreateDigitizer, LPCreateDigitizerFn);
        LPRES("IOHIDEventCreateDigitizerFingerEvent", gCreateFinger, LPCreateFingerFn);
        LPRES("IOHIDEventSetFloatValue", gSetFloat, LPSetFloatFn);
        LPRES("IOHIDEventSetIntegerValue", gSetInteger, LPSetIntegerFn);
        LPRES("IOHIDEventAppendEvent", gAppend, LPAppendFn);
        LPRES("IOHIDEventSetSenderID", gSetSenderID, LPSetSenderIDFn);
        LPRES("IOHIDEventGetSenderID", gGetSenderID, LPGetSenderIDFn);
        LPRES("IOHIDEventGetType", gGetType, LPGetTypeFn);
        LPRES("IOHIDEventSystemClientCreate", gCreateClient, LPCreateClientFn);
        LPRES("IOHIDEventSystemClientDispatchEvent", gDispatch, LPDispatchFn);
        LPRES("IOHIDEventSystemClientRegisterEventCallback", gRegisterCallback, LPRegisterCallbackFn);
        LPRES("IOHIDEventSystemClientScheduleWithRunLoop", gSchedule, LPScheduleFn);
        LPRES("IOHIDEventSystemClientUnregisterEventCallback", gUnregister, LPUnregisterFn);
        LPRES("IOHIDEventSystemClientUnscheduleWithRunLoop", gUnschedule, LPUnscheduleFn);
    });
}

static BOOL LPCoreSymbolsAvailable(void) {
    return gCreateDigitizer && gCreateFinger && gSetFloat && gSetInteger &&
           gAppend && gSetSenderID && gCreateClient && gDispatch;
}

static NSString *LPSenderIDCachePath(void) {
    NSString *library = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return [library stringByAppendingPathComponent:@"Preferences/com.25mao.leftpan.sb.senderid.plist"];
}

static void LPSenderIDCallback(void *target, void *refcon, void *queue, LPHIDEventRef event) {
    if (!event || !gGetType || !gGetSenderID) return;
    if (gGetType(event) != kLPDigitizerEventType) return;
    uint64_t senderID = gGetSenderID(event);
    if (!senderID) return;
    [LPHIDEventSender.shared commitSenderID:senderID];
}

#pragma mark - LPHIDStep

@implementation LPHIDStep
+ (instancetype)stepWithX:(CGFloat)x y:(CGFloat)y phase:(LPHIDTouchPhase)phase {
    LPHIDStep *step = [[self alloc] init];
    step.x = x;
    step.y = y;
    step.phase = phase;
    step.delayAfter = 0.014;
    return step;
}
@end

#pragma mark - LPHIDEventSender

@interface LPHIDEventSender ()
@property (nonatomic, assign) uint64_t senderID;
@property (nonatomic, assign) LPHIDEventSystemClientRef dispatchClient;
@property (nonatomic, assign) LPHIDEventSystemClientRef captureClient;
@end

@implementation LPHIDEventSender

+ (instancetype)shared {
    static LPHIDEventSender *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[self alloc] init];
        LPEnsureSymbols();
    });
    return instance;
}

- (BOOL)ready {
    return LPCoreSymbolsAvailable() && self.senderID != 0;
}

- (void)startCapturingSenderID {
    LPEnsureSymbols();
    if (!LPCoreSymbolsAvailable() || self.senderID) return;

    NSString *path = LPSenderIDCachePath();
    NSDictionary *cached = [NSDictionary dictionaryWithContentsOfFile:path];
    if (cached) {
        uint64_t cachedID = [cached[@"senderID"] unsignedLongLongValue];
        NSInteger cachedBoot = [cached[@"bootTime"] integerValue];
        NSInteger now = (NSInteger)[[NSDate date] timeIntervalSince1970];
        NSInteger boot = now - (NSInteger)[NSProcessInfo processInfo].systemUptime;
        if (cachedID && labs(cachedBoot - boot) <= 5) {
            self.senderID = cachedID;
            return;
        }
    }

    if (!gRegisterCallback || !gSchedule || !gCreateClient) return;
    self.captureClient = gCreateClient(kCFAllocatorDefault);
    if (!self.captureClient) return;
    gSchedule(self.captureClient, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    gRegisterCallback(self.captureClient, LPSenderIDCallback, NULL, NULL);
}

- (void)commitSenderID:(uint64_t)senderID {
    if (!senderID) return;
    self.senderID = senderID;

    NSInteger now = (NSInteger)[[NSDate date] timeIntervalSince1970];
    NSInteger boot = now - (NSInteger)[NSProcessInfo processInfo].systemUptime;
    NSDictionary *payload = @{ @"senderID": @(senderID), @"bootTime": @(boot) };
    [payload writeToFile:LPSenderIDCachePath() atomically:YES];

    LPHIDEventSystemClientRef client = self.captureClient;
    self.captureClient = NULL;
    if (client) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gUnregister) gUnregister(client);
            if (gUnschedule) gUnschedule(client, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
        });
    }
}

- (void)postSequence:(NSArray<LPHIDStep *> *)steps {
    if (!self.ready || !steps.count) return;
    [self postStepAtIndex:0 from:steps];
}

- (void)postStepAtIndex:(NSInteger)index from:(NSArray<LPHIDStep *> *)steps {
    if (index >= (NSInteger)steps.count) return;
    LPHIDStep *step = steps[index];
    [self postStep:step];

    NSTimeInterval delay = step.delayAfter > 0 ? step.delayAfter : 0.014;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf postStepAtIndex:index + 1 from:steps];
    });
}

- (void)postStep:(LPHIDStep *)step {
    if (!self.ready) return;

    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    if (screenSize.width <= 0 || screenSize.height <= 0) return;
    CGFloat nx = MIN(MAX(step.x / screenSize.width, 0.0), 1.0);
    CGFloat ny = MIN(MAX(step.y / screenSize.height, 0.0), 1.0);
    uint64_t now = mach_absolute_time();

    // Parent digitizer event: transducer type 3 (finger), index 99, identity 1.
    LPHIDEventRef parent = gCreateDigitizer(kCFAllocatorDefault, now, 3, 99, 1,
                                            0, 0, 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0);
    if (!parent) return;
    gSetInteger(parent, 0xb0019, 1);
    gSetInteger(parent, 0x4, 1);

    uint32_t eventMask;
    Boolean range;
    Boolean touch;
    switch (step.phase) {
        case LPHIDTouchPhaseDown: eventMask = 3; range = 1; touch = 1; break;
        case LPHIDTouchPhaseMove: eventMask = 4; range = 1; touch = 1; break;
        default:                  eventMask = 2; range = 0; touch = 0; break;
    }

    LPHIDEventRef finger = gCreateFinger(kCFAllocatorDefault, now, 1, 3, eventMask,
                                         nx, ny, 0.0, 0.0, 0.0, range, touch, 0);
    if (finger) {
        gSetFloat(finger, 0xb0014, 0.04f); // major radius
        gSetFloat(finger, 0xb0015, 0.04f); // minor radius
        gAppend(parent, finger);
        //appendEvent retains the child, matching the proven ZXTouch sequence.
    }

    gSetInteger(parent, 0xb0007, 0x23);
    gSetInteger(parent, 0xb0008, 0x1);
    gSetInteger(parent, 0xb0009, 0x1);
    gSetSenderID(parent, self.senderID);

    if (!self.dispatchClient) self.dispatchClient = gCreateClient(kCFAllocatorDefault);
    if (self.dispatchClient) gDispatch(self.dispatchClient, parent);
    CFRelease(parent);
}

@end
