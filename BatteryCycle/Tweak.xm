// 电池周期 Tweak.xm  (King 修改版)
// 记录拔掉充电器后的亮屏 / 熄屏时长
//
// 本版重点：
//   1. 彻底移除「首次使用必须充到 100%」限制：安装 / 重置后直接开始计时
//   2. 充电依旧冻结本轮；拔电继续跑计时，亮屏 / 熄屏分开累加
//   3. 状态文件缺失、损坏、字段不全 -> 自动重建默认状态
//   4. 全链路日志：路径、状态标记、充电 / 拔电 / 落盘事件
//   5. 手动重置：Darwin 通知或 .reset_request 文件
//   6. 运行期状态文件被清理工具删掉 -> 30 秒内自动重建
//   7. 停机空档 > 10 分钟不补，单次最多补 1 小时
//
// 状态文件：/var/mobile/Library/Preferences/BatteryCycleTime/state.plist

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <notify.h>
#import <math.h>
#import <sys/stat.h>
#import <unistd.h>

// ---------------------------------------------------------------- 常量

#define BCT_DIR        @"/var/mobile/Library/Preferences/BatteryCycleTime"
#define BCT_STATE      @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"
#define BCT_CORRUPT    @"/var/mobile/Library/Preferences/BatteryCycleTime/state.corrupt.plist"
#define BCT_LOG        @"/var/mobile/Library/Preferences/BatteryCycleTime/BatteryCycleTime.log"
#define BCT_RESET_FILE @"/var/mobile/Library/Preferences/BatteryCycleTime/.reset_request"
#define BCT_RESET_NOTI "com.netskao.batterycycletime.reset"

#define BCT_LOG_MAX_BYTES   (128 * 1024)
#define BCT_LOG_KEEP_LINES  300

// 原版常量（逐字节从二进制里读出来的）
static const NSTimeInterval kBCTSaveThrottle      = 30.0;    // 落盘节流
static const NSTimeInterval kBCTStartupCatchUp    = 600.0;   // 启动补时上限，超过就丢弃
static const NSTimeInterval kBCTAccumulateLimit   = 3600.0;  // 单次累计上限
static const NSTimeInterval kBCTStaleHeartbeat    = 86400.0; // 24h 没心跳视为卡死
static const float          kBCTBacklightOnLevel  = 0.01f;   // 背光判定阈值

// ---------------------------------------------------------------- 日志

static NSString *BCTTimestamp(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    });
    @synchronized (fmt) {
        return [fmt stringFromDate:[NSDate date]];
    }
}

static void BCTTrimLogIfNeeded(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attr = [fm attributesOfItemAtPath:BCT_LOG error:nil];
    unsigned long long size = [attr[NSFileSize] unsignedLongLongValue];
    if (size <= BCT_LOG_MAX_BYTES) return;

    NSString *content = [NSString stringWithContentsOfFile:BCT_LOG
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil];
    if (!content) return;
    NSArray *lines = [content componentsSeparatedByString:@"\n"];
    if (lines.count <= BCT_LOG_KEEP_LINES) return;

    NSRange keep = NSMakeRange(lines.count - BCT_LOG_KEEP_LINES, BCT_LOG_KEEP_LINES);
    NSString *tail = [[lines subarrayWithRange:keep] componentsJoinedByString:@"\n"];
    NSString *trimmed = [NSString stringWithFormat:@"=== log trimmed at %@ ===\n%@\n",
                         BCTTimestamp(), tail];
    [trimmed writeToFile:BCT_LOG atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void BCTLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[BatteryCycleTime] %@", msg);

    @synchronized (@"bct.log") {
        BCTTrimLogIfNeeded();

        NSFileManager *fm = [NSFileManager defaultManager];
        // 清缓存工具可能连整个目录一起删掉，日志也要能自愈重建，否则查不到任何线索
        if (![fm fileExistsAtPath:BCT_DIR]) {
            [fm createDirectoryAtPath:BCT_DIR
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755}
                            error:nil];
        }
        if (![fm fileExistsAtPath:BCT_LOG]) {
            [fm createFileAtPath:BCT_LOG contents:nil attributes:nil];
        }
        NSString *line = [NSString stringWithFormat:@"%@  %@\n", BCTTimestamp(), msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:BCT_LOG];
        if (!fh) return;
        @try {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (__unused NSException *e) {
        }
        [fh closeFile];
    }
}

// ---------------------------------------------------------------- 消息辅助

static id BCTIdCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    id (*fn)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    return fn(obj, sel);
}

static BOOL BCTBoolCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return NO;
    BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
    return fn(obj, sel);
}

static float BCTFloatCall(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return 0.0f;
    float (*fn)(id, SEL) = (float (*)(id, SEL))objc_msgSend;
    return fn(obj, sel);
}

// ---------------------------------------------------------------- 设备状态

static int gDisplayToken = 0;

// 屏幕是否点亮：1 亮 / 0 灭 / -1 未知
static int BCTScreenIsOn(NSString **source) {
    // 1) SpringBoard 背光控制器
    Class blCls = NSClassFromString(@"SBBacklightController");
    if (blCls) {
        id ctl = BCTIdCall((id)blCls, @selector(sharedInstance));
        id backlight = BCTIdCall(ctl, @selector(backlight));
        if (backlight) {
            float level = BCTFloatCall(backlight, @selector(backlightLevel));
            if (source) *source = @"backlight";
            return (level > kBCTBacklightOnLevel) ? 1 : 0;
        }
    }

    // 2) 锁屏管理器（backlight 拿不到时的兜底，原版同款路径）
    Class lsCls = NSClassFromString(@"SBLockScreenManager");
    if (lsCls) {
        id mgr = BCTIdCall((id)lsCls, @selector(sharedInstance));
        id lockstate = BCTIdCall(mgr, @selector(lockstate));
        if (lockstate && [lockstate respondsToSelector:@selector(isLocked)]) {
            if (source) *source = @"lockstate";
            return BCTBoolCall(lockstate, @selector(isLocked)) ? 0 : 1;
        }
    }

    // 3) IOKit 显示状态
    if (gDisplayToken == 0) {
        notify_register_check("com.apple.iokit.hid.displayStatus", &gDisplayToken);
    }
    if (gDisplayToken != 0) {
        uint64_t value = 0;
        if (notify_get_state(gDisplayToken, &value) == NOTIFY_STATUS_OK) {
            if (source) *source = @"displayStatus";
            return value != 0 ? 1 : 0;
        }
    }

    if (source) *source = @"unknown";
    return -1;
}

static NSInteger BCTBatteryStateRaw(void) {
    UIDevice *dev = [UIDevice currentDevice];
    if (!dev.batteryMonitoringEnabled) [dev setBatteryMonitoringEnabled:YES];
    return (NSInteger)dev.batteryState;
}

static BOOL BCTIsPluggedRaw(void) {
    // UIDeviceBatteryState: 0 unknown / 1 unplugged / 2 charging / 3 full
    return ((BCTBatteryStateRaw() & ~1) == 2);
}

static NSInteger BCTBatteryPercent(void) {
    UIDevice *dev = [UIDevice currentDevice];
    if (!dev.batteryMonitoringEnabled) [dev setBatteryMonitoringEnabled:YES];
    float level = dev.batteryLevel;
    if (level < 0.0f) return -1;
    return (NSInteger)llroundf(level * 100.0f);
}

static NSDate *BCTDateFromValue(id value) {
    if (![value isKindOfClass:[NSNumber class]]) return nil;
    return [NSDate dateWithTimeIntervalSince1970:[value doubleValue]];
}

static BOOL BCTIsNumber(id value) {
    return [value isKindOfClass:[NSNumber class]];
}

// ---------------------------------------------------------------- 引擎

@interface BCTEngine : NSObject {
    NSMutableDictionary *_state;
    dispatch_source_t _timer;
    BOOL _plugged;          // 上一轮是否插着电
    BOOL _dirty;
    BOOL _started;
    int _screen;            // 缓存的上一次屏幕状态
    NSInteger _idleTicks;    // 连续「未插电但没在计时」的秒数
    NSTimeInterval _lastSave;
    NSTimeInterval _lastExistCheck;
}
+ (instancetype)shared;
- (void)start;
@end

@implementation BCTEngine

+ (instancetype)shared {
    static BCTEngine *engine = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        engine = [[BCTEngine alloc] init];
    });
    return engine;
}

#pragma mark - 目录 / 文件

- (void)prepareDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:BCT_DIR isDirectory:&isDir] || !isDir) {
        NSError *err = nil;
        [fm createDirectoryAtPath:BCT_DIR
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755}
                            error:&err];
        if (err) {
            BCTLog(@"event=dir_create_failed path=%@ err=%@", BCT_DIR, err.localizedDescription);
        } else {
            BCTLog(@"event=dir_created path=%@", BCT_DIR);
        }
    }
}

- (NSMutableDictionary *)defaultStateWithReason:(NSString *)reason {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSInteger pct = BCTBatteryPercent();
    BOOL plugged = BCTIsPluggedRaw();
    NSString *src = @"unknown";
    int screen = BCTScreenIsOn(&src);

    NSMutableDictionary *s = [@{
        @"active":              @NO,
        @"hasStarted":          @NO,
        @"cycleStart":          @(now),
        @"screenOnSeconds":     @0,
        @"screenOffSeconds":    @0,
        @"lastTick":            @(now),
        @"lastTickScreenOn":    @(screen == 1),
        @"waitingForFullCharge": @NO,   // 兼容面板字段；恒为 NO，不再等满电
        @"waitingForUnplug":    @NO,
        @"sawFull":             @NO,
        @"lastCharging":        @(plugged),
        @"lastBatteryPercent":  @(pct),
        @"screenSource":        src,
        @"screenOnNow":         @(screen == 1),
        @"lastHeartbeat":       @(now),
    } mutableCopy];

    BCTLog(@"event=state_init reason=%@ path=%@ plugged=%d battery=%ld screen=%d",
           reason, BCT_STATE, plugged ? 1 : 0, (long)pct, screen);
    return s;
}

// 读状态：不存在 / 损坏 / 字段缺失都在这里兜住
- (NSMutableDictionary *)loadState:(BOOL *)rebuilt {
    NSFileManager *fm = [NSFileManager defaultManager];
    *rebuilt = NO;

    if (![fm fileExistsAtPath:BCT_STATE]) {
        BCTLog(@"event=state_missing path=%@ action=create_default", BCT_STATE);
        *rebuilt = YES;
        return [self defaultStateWithReason:@"file_missing"];
    }

    NSData *data = [NSData dataWithContentsOfFile:BCT_STATE];
    if (!data || data.length == 0) {
        BCTLog(@"event=state_unreadable path=%@ size=%lu action=create_default",
               BCT_STATE, (unsigned long)data.length);
        *rebuilt = YES;
        return [self defaultStateWithReason:@"file_empty"];
    }

    NSError *err = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data
                                                        options:NSPropertyListMutableContainersAndLeaves
                                                         format:NULL
                                                          error:&err];
    if (![plist isKindOfClass:[NSDictionary class]]) {
        // 留一份坏文件，方便事后查
        [fm removeItemAtPath:BCT_CORRUPT error:nil];
        [fm copyItemAtPath:BCT_STATE toPath:BCT_CORRUPT error:nil];
        BCTLog(@"event=state_corrupt path=%@ size=%lu err=%@ backup=%@ action=create_default",
               BCT_STATE, (unsigned long)data.length,
               err.localizedDescription ?: @"not_a_dictionary", BCT_CORRUPT);
        *rebuilt = YES;
        return [self defaultStateWithReason:@"parse_failed"];
    }

    NSMutableDictionary *s = [plist mutableCopy];
    return [self repairState:s rebuilt:rebuilt];
}

// 字段级修复：缺什么补什么，类型不对就改回默认
- (NSMutableDictionary *)repairState:(NSMutableDictionary *)s rebuilt:(BOOL *)rebuilt {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray *fixed = [NSMutableArray array];

    if (!BCTIsNumber(s[@"active"]))                { s[@"active"] = @NO;              [fixed addObject:@"active"]; }
    if (!BCTIsNumber(s[@"hasStarted"]))            { s[@"hasStarted"] = @NO;          [fixed addObject:@"hasStarted"]; }
    if (!BCTIsNumber(s[@"cycleStart"]))            { s[@"cycleStart"] = @(now);       [fixed addObject:@"cycleStart"]; }
    if (!BCTIsNumber(s[@"screenOnSeconds"]))       { s[@"screenOnSeconds"] = @0;      [fixed addObject:@"screenOnSeconds"]; }
    if (!BCTIsNumber(s[@"screenOffSeconds"]))      { s[@"screenOffSeconds"] = @0;     [fixed addObject:@"screenOffSeconds"]; }
    if (!BCTIsNumber(s[@"lastTick"]))              { s[@"lastTick"] = @(now);         [fixed addObject:@"lastTick"]; }
    if (!BCTIsNumber(s[@"lastTickScreenOn"]))      { s[@"lastTickScreenOn"] = @NO;    [fixed addObject:@"lastTickScreenOn"]; }
    // 本版彻底取消「等满电」：不管旧文件里残留的是 YES 还是别的，一律强制清零。
    // 这是清缓存/降级安装后仍能立刻计时的关键——旧版就是靠这个标记把人卡死。
    if (!BCTIsNumber(s[@"waitingForFullCharge"]) || [s[@"waitingForFullCharge"] boolValue]) {
        s[@"waitingForFullCharge"] = @NO;  [fixed addObject:@"waitingForFullCharge"];
    }
    if (!BCTIsNumber(s[@"waitingForUnplug"]))      { s[@"waitingForUnplug"] = @NO;    [fixed addObject:@"waitingForUnplug"]; }
    if (!BCTIsNumber(s[@"sawFull"]) || [s[@"sawFull"] boolValue]) {
        s[@"sawFull"] = @NO;             [fixed addObject:@"sawFull"];
    }
    if (!BCTIsNumber(s[@"lastCharging"]))          { s[@"lastCharging"] = @NO;        [fixed addObject:@"lastCharging"]; }
    if (!BCTIsNumber(s[@"lastBatteryPercent"]))    { s[@"lastBatteryPercent"] = @(-1);[fixed addObject:@"lastBatteryPercent"]; }
    if (!BCTIsNumber(s[@"lastHeartbeat"]))         { s[@"lastHeartbeat"] = @(now);    [fixed addObject:@"lastHeartbeat"]; }
    if (![s[@"screenSource"] isKindOfClass:[NSString class]]) { s[@"screenSource"] = @"unknown"; [fixed addObject:@"screenSource"]; }
    if (!BCTIsNumber(s[@"screenOnNow"]))           { s[@"screenOnNow"] = @NO;         [fixed addObject:@"screenOnNow"]; }

    // 数值合法性
    if ([s[@"screenOnSeconds"] doubleValue] < 0)  { s[@"screenOnSeconds"] = @0;  [fixed addObject:@"screenOnSeconds<0"]; }
    if ([s[@"screenOffSeconds"] doubleValue] < 0) { s[@"screenOffSeconds"] = @0; [fixed addObject:@"screenOffSeconds<0"]; }

    if (fixed.count > 0) {
        *rebuilt = YES;
        BCTLog(@"event=state_repaired path=%@ fields=%@ action=fix_in_place",
               BCT_STATE, [fixed componentsJoinedByString:@","]);
    } else {
        BCTLog(@"event=state_loaded path=%@ active=%d hasStarted=%d on=%.0f off=%.0f",
               BCT_STATE,
               [s[@"active"] boolValue] ? 1 : 0,
               [s[@"hasStarted"] boolValue] ? 1 : 0,
               [s[@"screenOnSeconds"] doubleValue],
               [s[@"screenOffSeconds"] doubleValue]);
    }
    return s;
}

#pragma mark - 落盘

- (void)save:(BOOL)force {
    if (!_state) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && !_dirty && (now - _lastSave) < kBCTSaveThrottle) return;

    @autoreleasepool {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:_state
                                                                  format:NSPropertyListBinaryFormat_v1_0
                                                                 options:0
                                                                   error:nil];
        if (!data) {
            BCTLog(@"event=save_failed step=serialize");
            return;
        }

        [self prepareDirectory];

        BOOL ok = [data writeToFile:BCT_STATE atomically:YES];
        if (!ok) {
            BCTLog(@"event=save_failed step=write path=%@", BCT_STATE);
            return;
        }

        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644}
                                         ofItemAtPath:BCT_STATE
                                                error:nil];

        // 万一跑在 root 进程里，把属主掰回 mobile，免得面板写不进去
        if (getuid() == 0) {
            chown(BCT_STATE.fileSystemRepresentation, 501, 501);
            chown(BCT_DIR.fileSystemRepresentation, 501, 501);
        }

        _dirty = NO;
        _lastSave = now;
    }
}

#pragma mark - 计时核心（原规则）

// 把 lastTick -> now 这段算进亮屏 / 熄屏
- (void)accumulate:(NSDate *)now {
    if (!_state) return;

    NSDate *lastTick = BCTDateFromValue(_state[@"lastTick"]);
    if (!lastTick) {
        _state[@"lastTick"] = @([now timeIntervalSince1970]);
        return;
    }

    NSTimeInterval delta = [now timeIntervalSinceDate:lastTick];
    if (delta <= 0) {
        _state[@"lastTick"] = @([now timeIntervalSince1970]);
        return;
    }

    // 补时上限：单次最多 3600 秒，超过的直接丢弃（防休眠/回拨把数字撑爆）
    if (delta > kBCTAccumulateLimit) delta = 0;

    if (delta <= 0) {
        _state[@"lastTick"] = @([now timeIntervalSince1970]);
        return;
    }

    if (![_state[@"active"] boolValue]) {
        _state[@"lastTick"] = @([now timeIntervalSince1970]);
        return;
    }

    if (_screen < 0) {                       // 屏幕状态未知，跳过这段
        _state[@"lastTick"] = @([now timeIntervalSince1970]);
        return;
    }

    NSString *key = (_screen == 1) ? @"screenOnSeconds" : @"screenOffSeconds";
    double value = [_state[key] doubleValue] + delta;
    _state[key] = @(value);
    _state[@"lastTick"] = @([now timeIntervalSince1970]);
    _dirty = YES;
}

// 插电：冻结本轮
- (void)endCycle:(NSDate *)now {
    if (![_state[@"active"] boolValue]) return;

    [self accumulate:now];
    _state[@"active"] = @NO;
    _state[@"cycleEnd"] = @([now timeIntervalSince1970]);
    _state[@"lastTick"] = @([now timeIntervalSince1970]);
    _state[@"waitingForUnplug"] = @YES;
    _dirty = YES;

    BCTLog(@"event=cycle_end at=%.0f on=%.0f off=%.0f",
           [now timeIntervalSince1970],
           [_state[@"screenOnSeconds"] doubleValue],
           [_state[@"screenOffSeconds"] doubleValue]);
    [self save:YES];
}

// 拔电：开新一轮
- (void)startCycle:(NSDate *)now {
    _state[@"active"] = @YES;
    _state[@"hasStarted"] = @YES;
    _state[@"cycleStart"] = @([now timeIntervalSince1970]);
    [_state removeObjectForKey:@"cycleEnd"];
    _state[@"screenOnSeconds"] = @0;
    _state[@"screenOffSeconds"] = @0;
    _state[@"lastTick"] = @([now timeIntervalSince1970]);
    _state[@"lastTickScreenOn"] = @(_screen == 1);
    _state[@"waitingForUnplug"] = @NO;
    _state[@"waitingForFullCharge"] = @NO;   // 面板兼容字段，恒 NO
    _state[@"screenOnNow"] = @(_screen == 1);
    _dirty = YES;

    BCTLog(@"event=cycle_start at=%.0f screen=%d", [now timeIntervalSince1970], _screen);
    [self save:YES];
}

// 手动重置：等于把状态文件丢掉重来
- (void)resetState:(NSString *)reason {
    BCTLog(@"event=manual_reset reason=%@", reason ?: @"unknown");
    [[NSFileManager defaultManager] removeItemAtPath:BCT_STATE error:nil];
    _state = [self defaultStateWithReason:reason ?: @"manual_reset"];
    _dirty = YES;
    [self save:YES];

    // 重置后立刻具备计时条件：插着电就先冻结（拔线继续），没插电直接开一轮
    if (!BCTIsPluggedRaw()) {
        [self startCycle:[NSDate date]];
    }
}

#pragma mark - 主循环

- (void)tick {
    if (!_state) return;

    @autoreleasepool {
        NSDate *now = [NSDate date];
        NSString *source = @"unknown";
        int screen = BCTScreenIsOn(&source);

        _state[@"screenSource"] = source ?: @"unknown";

        // 亮灭切换：先把上一段结算掉，再记录新起点
        if (screen >= 0 && screen != _screen) {
            [self accumulate:now];
            BCTLog(@"event=screen screen=%d source=%@ on=%.0f off=%.0f",
                   screen, source ?: @"unknown",
                   [_state[@"screenOnSeconds"] doubleValue],
                   [_state[@"screenOffSeconds"] doubleValue]);
            _screen = screen;
            _state[@"lastTick"] = @([now timeIntervalSince1970]);
            _state[@"lastTickScreenOn"] = @(screen == 1);
            _dirty = YES;
        } else if (screen < 0) {
            _screen = -1;
        }

        NSInteger batteryState = BCTBatteryStateRaw();
        BOOL plugged = ((batteryState & ~1) == 2);
        NSInteger percent = BCTBatteryPercent();
        BOOL wasPlugged = _plugged;

        if (plugged) {
            BOOL full = (percent > 99) || (batteryState == 3);
            if (full) {
                // 满电只是日志事件，不再作为「开启计时」的前置条件
                BCTLog(@"event=charge_full battery=%ld state=%ld",
                       (long)percent, (long)batteryState);
                _state[@"sawFull"] = @YES;
            }

            if (!wasPlugged) {
                BCTLog(@"event=plugged battery=%ld full=%d active=%d",
                       (long)percent, full ? 1 : 0, [_state[@"active"] boolValue] ? 1 : 0);
                [self endCycle:now];
                _state[@"waitingForUnplug"] = @YES;
            }
        } else {
            if (wasPlugged) {
                BOOL hasStarted = [_state[@"hasStarted"] boolValue];
                BCTLog(@"event=unplugged battery=%ld hasStarted=%d",
                       (long)percent, hasStarted ? 1 : 0);

                // 拔电就是新一轮的起点，不再看是否满过电
                [self startCycle:now];
                _idleTicks = 0;
            } else if (![_state[@"active"] boolValue]) {
                // 一直没插电、也没在计时（文件被清后进程没重启就会这样）。
                // 连续 5 秒都是这个状态才动手，避免电池状态抖动误判。
                _idleTicks++;
                if (_idleTicks >= 5) {
                    BCTLog(@"event=self_heal reason=idle_unplugged ticks=%ld action=start_cycle",
                           (long)_idleTicks);
                    _idleTicks = 0;
                    [self startCycle:now];
                }
            } else {
                _idleTicks = 0;
            }
        }

        _plugged = plugged;

        if ([_state[@"active"] boolValue]) {
            [self accumulate:now];
        }

        _state[@"lastCharging"] = @(plugged);
        _state[@"lastBatteryPercent"] = @(percent);
        _state[@"waitingForFullCharge"] = @NO;   // 面板兼容字段，恒 NO
        _state[@"screenOnNow"] = @(_screen == 1);
        _state[@"lastHeartbeat"] = @([now timeIntervalSince1970]);

        [self save:NO];

        // 清理工具把文件/目录删了：15 秒内自己长回来（清缓存后更快恢复）
        NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
        if (t - _lastExistCheck > 15.0) {
            _lastExistCheck = t;
            if (![[NSFileManager defaultManager] fileExistsAtPath:BCT_STATE]) {
                BCTLog(@"event=state_missing_runtime path=%@ action=recreate", BCT_STATE);
                [self save:YES];
            }
        }

        // 手动重置文件触发
        if ([[NSFileManager defaultManager] fileExistsAtPath:BCT_RESET_FILE]) {
            [[NSFileManager defaultManager] removeItemAtPath:BCT_RESET_FILE error:nil];
            [self resetState:@"reset_file"];
        }
    }
}

// 现在这份状态还算不算「能用的一轮」
- (BOOL)isUsableCycle {
    NSDate *start = BCTDateFromValue(_state[@"cycleStart"]);
    if (!start) return NO;
    NSDate *last = BCTDateFromValue(_state[@"lastTick"]);
    if (!last) return NO;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    // 起点是未来 / 心跳超过 24 小时没动 -> 认为是坏状态
    if ([start timeIntervalSince1970] > now + 60) return NO;
    if (now - [last timeIntervalSince1970] > kBCTStaleHeartbeat) return NO;
    return YES;
}

#pragma mark - 启动

- (void)start {
    if (_started) return;
    _started = YES;

    [self prepareDirectory];

    BOOL rebuilt = NO;
    _state = [self loadState:&rebuilt];

    UIDevice *dev = [UIDevice currentDevice];
    [dev setBatteryMonitoringEnabled:YES];

    NSString *src = @"unknown";
    _screen = BCTScreenIsOn(&src);
    _plugged = BCTIsPluggedRaw();

    // 不再有「等待充满」阶段：装好即用，充电只代表本轮冻结
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    // 启动补时：间隔小于 600 秒就补，超过就只挪 lastTick
    if (!_plugged) {
        BOOL active = [_state[@"active"] boolValue];
        BOOL waitingUnplug = [_state[@"waitingForUnplug"] boolValue];
        if (active || waitingUnplug) {
            NSDate *last = BCTDateFromValue(_state[@"lastTick"]);
            if (last && _screen >= 0) {
                NSTimeInterval gap = now - [last timeIntervalSince1970];
                if (gap > 0 && gap <= kBCTStartupCatchUp) {
                    [self accumulate:[NSDate date]];
                    BCTLog(@"event=startup_catchup gap=%.0f on=%.0f off=%.0f",
                           gap,
                           [_state[@"screenOnSeconds"] doubleValue],
                           [_state[@"screenOffSeconds"] doubleValue]);
                } else if (gap > kBCTStartupCatchUp) {
                    _state[@"lastTick"] = @(now);
                    BCTLog(@"event=startup_catchup_skipped gap=%.0f action=reset_lastTick", gap);
                }
            }
        }
    }

    // 启动自愈：只要拔着电又没在计时，就直接开一轮（原版这种情况会一直卡住）
    if (!_plugged && ![_state[@"active"] boolValue]) {
        BCTLog(@"event=self_heal reason=startup_unplugged rebuilt=%d action=start_cycle",
               rebuilt ? 1 : 0);
        [self startCycle:[NSDate date]];
    } else if (rebuilt) {
        [self save:YES];
    }

    // 卡死状态（心跳 24h 没动）拉回来
    if ([_state[@"active"] boolValue] && ![self isUsableCycle]) {
        BCTLog(@"event=self_heal reason=stale_state action=reset_cycle");
        [self startCycle:[NSDate date]];
    }

    [self registerNotifications];

    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                    dispatch_get_main_queue());
    if (_timer) {
        dispatch_source_set_timer(_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                                  (uint64_t)(1 * NSEC_PER_SEC),
                                  (uint64_t)(5 * NSEC_PER_SEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_timer, ^{
            __strong typeof(self) strongSelf = weakSelf;
            [strongSelf tick];
        });
        dispatch_resume(_timer);
    }

    BCTLog(@"event=engine_start path=%@ plugged=%d screen=%d active=%d",
           BCT_STATE, _plugged ? 1 : 0, _screen,
           [_state[@"active"] boolValue] ? 1 : 0);

    [self tick];
}

- (void)registerNotifications {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    [center addObserverForName:@"UIDeviceBatteryStateDidChangeNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf tick];
    }];

    [center addObserverForName:@"UIDeviceBatteryLevelDidChangeNotification"
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf tick];
    }];

    int token = 0;
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &token,
                             dispatch_get_main_queue(), ^(int t) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf tick];
    });
    notify_register_dispatch("com.apple.springboard.hasUnblankedScreen", &token,
                             dispatch_get_main_queue(), ^(int t) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf tick];
    });
    notify_register_dispatch("com.apple.iokit.hid.displayStatus", &token,
                             dispatch_get_main_queue(), ^(int t) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf tick];
    });
    notify_register_dispatch(BCT_RESET_NOTI, &token,
                             dispatch_get_main_queue(), ^(int t) {
        __weak typeof(self) weakSelf = self;
        __strong typeof(self) strongSelf = weakSelf;
        [strongSelf resetState:@"darwin_notify"];
    });
}

@end

// ---------------------------------------------------------------- 入口

__attribute__((constructor))
static void BCTInitialize(void) {
    @autoreleasepool {
        // SpringBoard 刚起来时电池服务可能还没好，等两秒再进主循环
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                [[BCTEngine shared] start];
            }
        });
    }
}
