// BatteryCycleEmbeddedSettings.xm v29 — 自包含插件「手机亮屏」
//
// v0.6.6 修复：电池页切换「过去24小时/过去10天」时不闪跳，且保留「手机亮屏」入口行。
//   v0.6.5 用数据源级 -specifiers hook 消除了闪跳，但 iOS15 电池页 reload 不走该 getter，
//   导致入口行消失。本版恢复 insertContiguousSpecifiers 同步插入（与系统刷新同一帧），
//   删掉 dispatch_after 0.05s 与 prepareSpecifiersMetadata 两个闪跳因素，并移除无效的数据源 hook。
//   根因：切换时间段触发系统 -reloadSpecifiers 重建表格，v0.6.4 的 hook 在 %orig
//   之后 dispatch_after 0.05s 再 insertContiguousSpecifiers + prepareSpecifiersMetadata
//   把「手机亮屏」行插回，导致表格被刷两次(间隔 50ms)，肉眼可见闪跳。
//   数据源级 hook(BCTNewSpecifiers) 保留作死代码不再安装——实测 iOS15 不走该 getter。
//
// v0.6.4 修复：回退 v0.6.2 的错误事件判定（该版把屏幕点亮也判成熄屏，亮屏几乎不涨）。
//   根因：真机上 hasBlankedScreen 在「点亮+熄灭」时都会触发，而 hasUnblankedScreen
//   这个通知名在 iOS 15 上不存在；v0.6.2 把前者写死为熄屏(0)、后者写死为亮屏(1)但从不触发，
//   导致 gSBBlankState 一旦变 0 就永远卡在 0，全部时间被算进熄屏。
//   v0.6.4：亮灭判定改回以 IOKit displayStatus 的 notify_get_state 为准（1=亮屏/0=熄屏，
//   旧版大量真机日志证实稳定可靠），hasBlankedScreen 仅作为「立即重算」的事件触发器，
//   事件回调内不写死任何状态。保留 ds/sb 诊断字段用于真机核对。
//
// v29（自包含）：把计时引擎并入本 dylib，不再依赖「电池周期」主插件。
//   同一个 dylib 按进程分流：
//     - SpringBoard：后台计时，写 state.plist（亮屏/熄屏/合计）
//     - Preferences：在「设置 → 电池 → 电池健康」下方插入入口，点开只读显示三行
//   这样用户只需装一个「手机亮屏」即可看到三行数字，无需再装「电池周期」。
//   v29 附加：二级页顶部「本轮」标题去掉，其余显示不变。
//
// 历史机制（v18~v28 保留）：
//   电池页 BatteryUIController 覆盖 didSelect 且走系统 specifier 映射，
//   故用 objc runtime 动态替换 -specifiers / -tableView:didSelectRowAtIndexPath:，
//   数据源级插行 + 点击按 identifier/文字拦截手动 push，避免误触「电池健康」。
//   二级页用原生 UITableViewController + Grouped 表格，全部 @try/@catch 防闪退。
//
// 状态文件：/var/mobile/Library/Preferences/BatteryCycleTime/state.plist

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>
#import <math.h>
#import <sys/stat.h>
#include <unistd.h>
#include <dispatch/dispatch.h>

@class PSSpecifier;
@interface PSListController (BCTPrivate)
- (void)pushController:(id)controller;
- (void)reloadSpecifiers;
- (void)prepareSpecifiersMetadata;
- (UITableView *)tableView;
- (PSSpecifier *)specifierAtIndexPath:(NSIndexPath *)indexPath;
- (PSSpecifier *)specifierForIndexPath:(NSIndexPath *)indexPath;
@end

// ---------------------------------------------------------------- 常量
#define BCT_DIR        @"/var/mobile/Library/Preferences/BatteryCycleTime"
#define BCT_STATE      @"/var/mobile/Library/Preferences/BatteryCycleTime/state.plist"
#define BCT_CORRUPT    @"/var/mobile/Library/Preferences/BatteryCycleTime/state.corrupt.plist"
#define BCT_LOG        @"/var/mobile/Library/Preferences/BatteryCycleTime/BatteryCycleTime.log"
#define BCT_RESET_FILE @"/var/mobile/Library/Preferences/BatteryCycleTime/.reset_request"
#define BCT_RESET_NOTI "com.netskao.batterycycletime.reset"
#define BCT_LOG_MAX_BYTES   (128 * 1024)
#define BCT_LOG_KEEP_LINES  300

#define BCT_ROW_ID     @"BCT_EMBEDDED_BATTERY_CYCLE_V20"
#define BCT_ROW_TITLE  @"手机亮屏"
#define BCT_ACTION     @"bctOpenEmbedded:"

static const NSTimeInterval kBCTSaveThrottle      = 30.0;
static const NSTimeInterval kBCTStartupCatchUp    = 600.0;
static const NSTimeInterval kBCTAccumulateLimit   = 3600.0;
static const NSTimeInterval kBCTStaleHeartbeat    = 86400.0;
static const float          kBCTBacklightOnLevel  = 0.01f;

// ---------------- 设置页调试日志（写 BCTSettingsDebug.log，多路径兜底）----------------
static NSArray *BCTLogPaths(void) {
    return @[@"/var/mobile/Library/Caches/BCTSettingsDebug.log",
             @"/var/mobile/Media/BCTSettingsDebug.log",
             @"/tmp/BCTSettingsDebug.log",
             @"/var/jb/var/mobile/Library/Caches/BCTSettingsDebug.log"];
}

static void BCTWriteDebug(NSString *text) {
    NSString *line = [text stringByAppendingString:@"\n"];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    for (NSString *path in BCTLogPaths()) {
        @try {
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:path]) {
                [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:NULL];
                [fm createFileAtPath:path contents:nil attributes:nil];
            }
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                [fh seekToEndOfFile];
                [fh writeData:data];
                [fh closeFile];
            }
        } @catch (NSException *e) { /* 日志失败绝不影响功能 */ }
    }
}

// ---------------- 计时引擎日志（写 BatteryCycleTime.log）----------------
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
                                                 encoding:NSUTF8StringEncoding error:nil];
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
    NSLog(@"[BCTEmbedded] %@", msg);
    @synchronized (@"bct.log") {
        BCTTrimLogIfNeeded();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:BCT_DIR]) {
            [fm createDirectoryAtPath:BCT_DIR withIntermediateDirectories:YES
                            attributes:@{NSFilePosixPermissions: @0755} error:nil];
        }
        if (![fm fileExistsAtPath:BCT_LOG]) {
            [fm createFileAtPath:BCT_LOG contents:nil attributes:nil];
        }
        NSString *line = [NSString stringWithFormat:@"%@  %@\n", BCTTimestamp(), msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:BCT_LOG];
        if (!fh) return;
        @try { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; }
        @catch (__unused NSException *e) { }
        [fh closeFile];
    }
}

// ---------------- 消息辅助 / 设备状态 ----------------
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

static int gDisplayToken = 0;

// v0.6.4：事件回调只作为「立即重算」触发器，不再维护任何写死状态。
// hasBlankedScreen 在点亮/熄灭都会触发，不能靠它推断亮灭；hasUnblankedScreen 在 iOS 15 不存在。
// 保留一个事件计数器仅用于诊断日志观察通知是否到达，不参与任何判定。
static volatile int gScreenEventCount = 0;

// 读 IOKit displayStatus 原始值，仅用于诊断对比（不参与主判定）
static int BCTDisplayStatusRaw(void) {
    if (gDisplayToken == 0) {
        notify_register_check("com.apple.iokit.hid.displayStatus", &gDisplayToken);
    }
    if (gDisplayToken != 0) {
        uint64_t value = 0;
        if (notify_get_state(gDisplayToken, &value) == NOTIFY_STATUS_OK) {
            return value != 0 ? 1 : 0;
        }
    }
    return -1;
}

static int BCTScreenIsOn(NSString **source) {
    // v0.6.4：以 IOKit displayStatus 实时状态为准（1=亮屏/0=熄屏）。
    // 这是每次调用都重新 notify_get_state 的实时值，不像 v0.6.2 的事件状态会卡死。
    // 旧版真机日志（2026-12-19 全天）证实 displayStatus 亮灭切换与累加均正确。
    int ds = BCTDisplayStatusRaw();
    if (ds >= 0) {
        if (source) *source = @"displayStatus";
        return ds;
    }
    // 兜底：背光亮度（displayStatus token 暂不可用时）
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
    // 兜底：锁屏状态
    Class lsCls = NSClassFromString(@"SBLockScreenManager");
    if (lsCls) {
        id mgr = BCTIdCall((id)lsCls, @selector(sharedInstance));
        id lockstate = BCTIdCall(mgr, @selector(lockstate));
        if (lockstate && [lockstate respondsToSelector:@selector(isLocked)]) {
            if (source) *source = @"lockstate";
            return BCTBoolCall(lockstate, @selector(isLocked)) ? 0 : 1;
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

// ================================================================ 计时引擎
@interface BCTEngine : NSObject {
    NSMutableDictionary *_state;
    dispatch_source_t _timer;
    BOOL _plugged;
    BOOL _dirty;
    BOOL _started;
    int _screen;
    NSInteger _idleTicks;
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
    dispatch_once(&once, ^{ engine = [[BCTEngine alloc] init]; });
    return engine;
}

- (void)prepareDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:BCT_DIR isDirectory:&isDir] || !isDir) {
        NSError *err = nil;
        [fm createDirectoryAtPath:BCT_DIR withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0755} error:&err];
        if (err) BCTLog(@"event=dir_create_failed path=%@ err=%@", BCT_DIR, err.localizedDescription);
        else     BCTLog(@"event=dir_created path=%@", BCT_DIR);
    }
}

- (NSMutableDictionary *)defaultStateWithReason:(NSString *)reason {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSInteger pct = BCTBatteryPercent();
    BOOL plugged = BCTIsPluggedRaw();
    NSString *src = @"unknown";
    int screen = BCTScreenIsOn(&src);
    NSMutableDictionary *s = [@{
        @"active": @NO, @"hasStarted": @NO, @"cycleStart": @(now),
        @"screenOnSeconds": @0, @"screenOffSeconds": @0, @"lastTick": @(now),
        @"lastTickScreenOn": @(screen == 1),
        @"waitingForFullCharge": @NO, @"waitingForUnplug": @NO, @"sawFull": @NO,
        @"lastCharging": @(plugged), @"lastBatteryPercent": @(pct),
        @"screenSource": src, @"screenOnNow": @(screen == 1), @"lastHeartbeat": @(now),
    } mutableCopy];
    BCTLog(@"event=state_init reason=%@ path=%@ plugged=%d battery=%ld screen=%d",
           reason, BCT_STATE, plugged ? 1 : 0, (long)pct, screen);
    return s;
}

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
                                                         format:NULL error:&err];
    if (![plist isKindOfClass:[NSDictionary class]]) {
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

- (NSMutableDictionary *)repairState:(NSMutableDictionary *)s rebuilt:(BOOL *)rebuilt {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray *fixed = [NSMutableArray array];
    if (!BCTIsNumber(s[@"active"]))             { s[@"active"] = @NO;        [fixed addObject:@"active"]; }
    if (!BCTIsNumber(s[@"hasStarted"]))         { s[@"hasStarted"] = @NO;    [fixed addObject:@"hasStarted"]; }
    if (!BCTIsNumber(s[@"cycleStart"]))         { s[@"cycleStart"] = @(now); [fixed addObject:@"cycleStart"]; }
    if (!BCTIsNumber(s[@"screenOnSeconds"]))    { s[@"screenOnSeconds"] = @0; [fixed addObject:@"screenOnSeconds"]; }
    if (!BCTIsNumber(s[@"screenOffSeconds"]))   { s[@"screenOffSeconds"] = @0; [fixed addObject:@"screenOffSeconds"]; }
    if (!BCTIsNumber(s[@"lastTick"]))           { s[@"lastTick"] = @(now);   [fixed addObject:@"lastTick"]; }
    if (!BCTIsNumber(s[@"lastTickScreenOn"]))   { s[@"lastTickScreenOn"] = @NO; [fixed addObject:@"lastTickScreenOn"]; }
    if (!BCTIsNumber(s[@"waitingForFullCharge"]) || [s[@"waitingForFullCharge"] boolValue]) {
        s[@"waitingForFullCharge"] = @NO; [fixed addObject:@"waitingForFullCharge"];
    }
    if (!BCTIsNumber(s[@"waitingForUnplug"]))   { s[@"waitingForUnplug"] = @NO; [fixed addObject:@"waitingForUnplug"]; }
    if (!BCTIsNumber(s[@"sawFull"]) || [s[@"sawFull"] boolValue]) {
        s[@"sawFull"] = @NO; [fixed addObject:@"sawFull"];
    }
    if (!BCTIsNumber(s[@"lastCharging"]))       { s[@"lastCharging"] = @NO; [fixed addObject:@"lastCharging"]; }
    if (!BCTIsNumber(s[@"lastBatteryPercent"])) { s[@"lastBatteryPercent"] = @(-1); [fixed addObject:@"lastBatteryPercent"]; }
    if (!BCTIsNumber(s[@"lastHeartbeat"]))      { s[@"lastHeartbeat"] = @(now); [fixed addObject:@"lastHeartbeat"]; }
    if (![s[@"screenSource"] isKindOfClass:[NSString class]]) { s[@"screenSource"] = @"unknown"; [fixed addObject:@"screenSource"]; }
    if (!BCTIsNumber(s[@"screenOnNow"]))        { s[@"screenOnNow"] = @NO; [fixed addObject:@"screenOnNow"]; }
    if ([s[@"screenOnSeconds"] doubleValue] < 0)  { s[@"screenOnSeconds"] = @0; [fixed addObject:@"screenOnSeconds<0"]; }
    if ([s[@"screenOffSeconds"] doubleValue] < 0) { s[@"screenOffSeconds"] = @0; [fixed addObject:@"screenOffSeconds<0"]; }
    if (fixed.count > 0) {
        *rebuilt = YES;
        BCTLog(@"event=state_repaired path=%@ fields=%@ action=fix_in_place",
               BCT_STATE, [fixed componentsJoinedByString:@","]);
    } else {
        BCTLog(@"event=state_loaded path=%@ active=%d hasStarted=%d on=%.0f off=%.0f",
               BCT_STATE, [s[@"active"] boolValue] ? 1 : 0,
               [s[@"hasStarted"] boolValue] ? 1 : 0,
               [s[@"screenOnSeconds"] doubleValue], [s[@"screenOffSeconds"] doubleValue]);
    }
    return s;
}

- (void)save:(BOOL)force {
    if (!_state) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && !_dirty && (now - _lastSave) < kBCTSaveThrottle) return;
    @autoreleasepool {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:_state
                                              format:NSPropertyListBinaryFormat_v1_0
                                             options:0 error:nil];
        if (!data) { BCTLog(@"event=save_failed step=serialize"); return; }
        [self prepareDirectory];
        BOOL ok = [data writeToFile:BCT_STATE atomically:YES];
        if (!ok) { BCTLog(@"event=save_failed step=write path=%@", BCT_STATE); return; }
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644}
                                         ofItemAtPath:BCT_STATE error:nil];
        if (getuid() == 0) {
            chown(BCT_STATE.fileSystemRepresentation, 501, 501);
            chown(BCT_DIR.fileSystemRepresentation, 501, 501);
        }
        _dirty = NO;
        _lastSave = now;
    }
}

- (void)accumulate:(NSDate *)now {
    if (!_state) return;
    NSDate *lastTick = BCTDateFromValue(_state[@"lastTick"]);
    if (!lastTick) { _state[@"lastTick"] = @([now timeIntervalSince1970]); return; }
    NSTimeInterval delta = [now timeIntervalSinceDate:lastTick];
    if (delta <= 0) { _state[@"lastTick"] = @([now timeIntervalSince1970]); return; }
    if (delta > kBCTAccumulateLimit) delta = 0;
    if (delta <= 0) { _state[@"lastTick"] = @([now timeIntervalSince1970]); return; }
    if (![_state[@"active"] boolValue]) { _state[@"lastTick"] = @([now timeIntervalSince1970]); return; }
    if (_screen < 0) { _state[@"lastTick"] = @([now timeIntervalSince1970]); return; }
    NSString *key = (_screen == 1) ? @"screenOnSeconds" : @"screenOffSeconds";
    double value = [_state[key] doubleValue] + delta;
    _state[key] = @(value);
    _state[@"lastTick"] = @([now timeIntervalSince1970]);
    _dirty = YES;
}

- (void)endCycle:(NSDate *)now {
    if (![_state[@"active"] boolValue]) return;
    [self accumulate:now];
    _state[@"active"] = @NO;
    _state[@"cycleEnd"] = @([now timeIntervalSince1970]);
    _state[@"lastTick"] = @([now timeIntervalSince1970]);
    _state[@"waitingForUnplug"] = @YES;
    _dirty = YES;
    BCTLog(@"event=cycle_end at=%.0f on=%.0f off=%.0f", [now timeIntervalSince1970],
           [_state[@"screenOnSeconds"] doubleValue], [_state[@"screenOffSeconds"] doubleValue]);
    [self save:YES];
}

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
    _state[@"waitingForFullCharge"] = @NO;
    _state[@"screenOnNow"] = @(_screen == 1);
    _dirty = YES;
    BCTLog(@"event=cycle_start at=%.0f screen=%d", [now timeIntervalSince1970], _screen);
    [self save:YES];
}

- (void)resetState:(NSString *)reason {
    BCTLog(@"event=manual_reset reason=%@", reason ?: @"unknown");
    [[NSFileManager defaultManager] removeItemAtPath:BCT_STATE error:nil];
    _state = [self defaultStateWithReason:reason ?: @"manual_reset"];
    _dirty = YES;
    [self save:YES];
    if (!BCTIsPluggedRaw()) [self startCycle:[NSDate date]];
}

- (void)tick {
    if (!_state) return;
    @autoreleasepool {
        NSDate *now = [NSDate date];
        NSString *source = @"unknown";
        int screen = BCTScreenIsOn(&source);
        _state[@"screenSource"] = source ?: @"unknown";
        if (screen >= 0 && screen != _screen) {
            [self accumulate:now];
            BCTLog(@"event=screen screen=%d source=%@ on=%.0f off=%.0f ds=%d ev=%d",
                   screen, source ?: @"unknown",
                   [_state[@"screenOnSeconds"] doubleValue], [_state[@"screenOffSeconds"] doubleValue],
                   BCTDisplayStatusRaw(), gScreenEventCount);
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
                BCTLog(@"event=charge_full battery=%ld state=%ld", (long)percent, (long)batteryState);
                _state[@"sawFull"] = @YES;
            }
            if (!wasPlugged) {
                BCTLog(@"event=plugged battery=%ld full=%d active=%d", (long)percent, full ? 1 : 0,
                       [_state[@"active"] boolValue] ? 1 : 0);
                [self endCycle:now];
                _state[@"waitingForUnplug"] = @YES;
            }
        } else {
            if (wasPlugged) {
                BOOL hasStarted = [_state[@"hasStarted"] boolValue];
                BCTLog(@"event=unplugged battery=%ld hasStarted=%d", (long)percent, hasStarted ? 1 : 0);
                [self startCycle:now];
                _idleTicks = 0;
            } else if (![_state[@"active"] boolValue]) {
                _idleTicks++;
                if (_idleTicks >= 5) {
                    BCTLog(@"event=self_heal reason=idle_unplugged ticks=%ld action=start_cycle", (long)_idleTicks);
                    _idleTicks = 0;
                    [self startCycle:now];
                }
            } else {
                _idleTicks = 0;
            }
        }
        _plugged = plugged;
        if ([_state[@"active"] boolValue]) [self accumulate:now];
        _state[@"lastCharging"] = @(plugged);
        _state[@"lastBatteryPercent"] = @(percent);
        _state[@"waitingForFullCharge"] = @NO;
        _state[@"screenOnNow"] = @(_screen == 1);
        _state[@"lastHeartbeat"] = @([now timeIntervalSince1970]);
        [self save:NO];
        NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
        if (t - _lastExistCheck > 15.0) {
            _lastExistCheck = t;
            if (![[NSFileManager defaultManager] fileExistsAtPath:BCT_STATE]) {
                BCTLog(@"event=state_missing_runtime path=%@ action=recreate", BCT_STATE);
                [self save:YES];
            }
        }
        if ([[NSFileManager defaultManager] fileExistsAtPath:BCT_RESET_FILE]) {
            [[NSFileManager defaultManager] removeItemAtPath:BCT_RESET_FILE error:nil];
            [self resetState:@"reset_file"];
        }
    }
}

- (BOOL)isUsableCycle {
    NSDate *start = BCTDateFromValue(_state[@"cycleStart"]);
    if (!start) return NO;
    NSDate *last = BCTDateFromValue(_state[@"lastTick"]);
    if (!last) return NO;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if ([start timeIntervalSince1970] > now + 60) return NO;
    if (now - [last timeIntervalSince1970] > kBCTStaleHeartbeat) return NO;
    return YES;
}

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
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!_plugged) {
        BOOL active = [_state[@"active"] boolValue];
        BOOL waitingUnplug = [_state[@"waitingForUnplug"] boolValue];
        if (active || waitingUnplug) {
            NSDate *last = BCTDateFromValue(_state[@"lastTick"]);
            if (last && _screen >= 0) {
                NSTimeInterval gap = now - [last timeIntervalSince1970];
                if (gap > 0 && gap <= kBCTStartupCatchUp) {
                    [self accumulate:[NSDate date]];
                    BCTLog(@"event=startup_catchup gap=%.0f on=%.0f off=%.0f", gap,
                           [_state[@"screenOnSeconds"] doubleValue], [_state[@"screenOffSeconds"] doubleValue]);
                } else if (gap > kBCTStartupCatchUp) {
                    _state[@"lastTick"] = @(now);
                    BCTLog(@"event=startup_catchup_skipped gap=%.0f action=reset_lastTick", gap);
                }
            }
        }
    }
    if (!_plugged && ![_state[@"active"] boolValue]) {
        BCTLog(@"event=self_heal reason=startup_unplugged rebuilt=%d action=start_cycle", rebuilt ? 1 : 0);
        [self startCycle:[NSDate date]];
    } else if (rebuilt) {
        [self save:YES];
    }
    if ([_state[@"active"] boolValue] && ![self isUsableCycle]) {
        BCTLog(@"event=self_heal reason=stale_state action=reset_cycle");
        [self startCycle:[NSDate date]];
    }
    [self registerNotifications];
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (_timer) {
        dispatch_source_set_timer(_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                                  (uint64_t)(1 * NSEC_PER_SEC), (uint64_t)(5 * NSEC_PER_SEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_timer, ^{
            __strong typeof(self) strongSelf = weakSelf;
            [strongSelf tick];
        });
        dispatch_resume(_timer);
    }
    BCTLog(@"event=engine_start path=%@ plugged=%d screen=%d active=%d",
           BCT_STATE, _plugged ? 1 : 0, _screen, [_state[@"active"] boolValue] ? 1 : 0);
    [self tick];
}

- (void)registerNotifications {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserverForName:@"UIDeviceBatteryStateDidChangeNotification" object:nil
                         queue:[NSOperationQueue mainQueue]
                     usingBlock:^(__unused NSNotification *note) {
        __weak typeof(self) weakSelf = self; [weakSelf tick];
    }];
    [center addObserverForName:@"UIDeviceBatteryLevelDidChangeNotification" object:nil
                         queue:[NSOperationQueue mainQueue]
                     usingBlock:^(__unused NSNotification *note) {
        __weak typeof(self) weakSelf = self; [weakSelf tick];
    }];
    int token = 0;
    // v0.6.4：hasBlankedScreen 在点亮/熄灭都触发，仅作「立即重算」触发器，绝不写死状态。
    // 真实亮灭由 BCTScreenIsOn 每次实时读 displayStatus 得到。
    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &token,
                             dispatch_get_main_queue(), ^(int t) {
        gScreenEventCount++;
        __weak typeof(self) weakSelf = self; [weakSelf tick];
    });
    notify_register_dispatch("com.apple.iokit.hid.displayStatus", &token,
                             dispatch_get_main_queue(), ^(int t) {
        gScreenEventCount++;
        __weak typeof(self) weakSelf = self; [weakSelf tick];
    });
    notify_register_dispatch(BCT_RESET_NOTI, &token,
                             dispatch_get_main_queue(), ^(int t) {
        __weak typeof(self) weakSelf = self; [weakSelf resetState:@"darwin_notify"];
    });
}

@end

// ================================================================ 设置页显示部分
static double BCTSafeDouble(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [v doubleValue];
    if ([v isKindOfClass:[NSDate class]])   return [(NSDate *)v timeIntervalSince1970];
    return 0;
}
static BOOL BCTSafeBool(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return NO;
}
static NSString *BCTFormatHMS(double sec) {
    if (sec < 0 || isnan(sec) || isinf(sec)) sec = 0;
    long t = (long)floor(sec);
    return [NSString stringWithFormat:@"%ld:%02ld:%02ld", t/3600, (t%3600)/60, t%60];
}

@interface BCTCycleTableController : UITableViewController
@property (nonatomic, strong) NSTimer *bctTimer;
@property (nonatomic, strong) NSArray *bctValues;
@property (nonatomic) double bctBaseOn;
@property (nonatomic) double bctBaseOff;
@property (nonatomic) NSTimeInterval bctBaseTime;
@property (nonatomic) NSTimeInterval bctLastPlistTick;
@property (nonatomic) BOOL bctFrozen;
@property (nonatomic) BOOL bctOnNow;
@property (nonatomic) BOOL bctReady;
@end

@implementation BCTCycleTableController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) self.title = @"手机亮屏";
    return self;
}

- (NSDictionary *)bctReadState {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:BCT_STATE];
        if (!data || !data.length) return nil;
        NSError *err = nil;
        id obj = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:NULL error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) return nil;
        return (NSDictionary *)obj;
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"STATE READ ERROR: %@", e]);
        return nil;
    }
}

- (void)bctRefreshValues {
    @try {
        NSDictionary *st = [self bctReadState];
        if (!st) st = @{};
        double on  = BCTSafeDouble([st objectForKey:@"screenOnSeconds"]);
        double off = BCTSafeDouble([st objectForKey:@"screenOffSeconds"]);
        NSTimeInterval tick = BCTSafeDouble([st objectForKey:@"lastTick"]);
        BOOL active = BCTSafeBool([st objectForKey:@"active"]);
        BOOL onNow  = BCTSafeBool([st objectForKey:@"screenOnNow"]);
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!self.bctReady || tick != self.bctLastPlistTick) {
            self.bctBaseOn = on; self.bctBaseOff = off; self.bctBaseTime = now;
            self.bctLastPlistTick = tick; self.bctFrozen = !active;
            self.bctOnNow = onNow; self.bctReady = YES;
        }
        double delta = now - self.bctBaseTime;
        if (delta < 0 || delta > 3600) delta = 0;
        double liveOn = self.bctBaseOn;
        double liveOff = self.bctBaseOff;
        if (!self.bctFrozen && delta > 0) {
            if (self.bctOnNow) liveOn += delta; else liveOff += delta;
        }
        self.bctValues = @[BCTFormatHMS(liveOn), BCTFormatHMS(liveOff),
                           BCTFormatHMS(liveOn + liveOff)];
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"REFRESH ERROR: %@", e]);
        if (!self.bctValues) {
            self.bctValues = @[@"00:00:00", @"00:00:00", @"00:00:00"];
        }
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return 3; }
// v29：去掉顶部「本轮」标题，其余显示不变
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec { return nil; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    static NSString *iden = @"BCTCycleCell";
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:iden];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                    reuseIdentifier:iden];
    }
    NSArray *titles = @[@"亮屏", @"熄屏", @"合计"];
    cell.textLabel.text = titles[ip.row];
    if (ip.row < (NSInteger)self.bctValues.count) {
        cell.detailTextLabel.text = self.bctValues[ip.row];
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    BCTWriteDebug(@"SECOND PAGE viewDidLoad loaded");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    BCTWriteDebug(@"SECOND PAGE viewWillAppear");
    [self bctRefreshValues];
    if (!self.bctTimer) {
        __weak typeof(self) weakSelf = self;
        self.bctTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
                                                         block:^(NSTimer *t) {
            __strong typeof(weakSelf) self = weakSelf;
            if (self) [self bctRefreshValues];
        }];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.bctTimer invalidate];
    self.bctTimer = nil;
}

@end

// ---------------- PSLinkCell action ----------------
static void BCTEmbeddedOpen(id self, SEL _cmd, id spec) {
    BCTWriteDebug(@"ACTION bctOpenEmbedded fired");
    @try {
        BCTCycleTableController *vc = [[BCTCycleTableController alloc] init];
        UINavigationController *nav = [(UIViewController *)self navigationController];
        if (nav) [nav pushViewController:vc animated:YES];
        else     [(PSListController *)self pushController:vc];
        BCTWriteDebug(@"ACTION push done");
    } @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"ACTION ERROR: %@", e]);
    }
}

static void BCTEnsureActionMethod(Class cls) {
    if (!cls) return;
    SEL sel = NSSelectorFromString(BCT_ACTION);
    if ([cls instancesRespondToSelector:sel]) {
        Method m = class_getInstanceMethod(cls, sel);
        if (m) method_setImplementation(m, (IMP)BCTEmbeddedOpen);
        return;
    }
    class_addMethod(cls, sel, (IMP)BCTEmbeddedOpen, "v@:@");
}

static IMP BCTOrigSpecifiers = NULL;
static IMP BCTOrigDidSelect  = NULL;
static BOOL BCTHooksInstalled = NO;
static BOOL BCTInInject = NO;            // v0.6.6：重入保护，防止 insert 触发的 reload 递归
static Class BCTHookedClass = Nil;

static BOOL BCTIsMyRow(PSSpecifier *s) {
    if (![s isKindOfClass:[PSSpecifier class]]) return NO;
    NSString *sid = [s identifier] ?: @"";
    if ([sid isEqualToString:BCT_ROW_ID]) return YES;
    if ([sid isEqualToString:BCT_ROW_TITLE] ||
        [sid hasPrefix:[BCT_ROW_TITLE stringByAppendingString:@"."]]) return YES;
    id title = [s propertyForKey:@"title"];
    if ([title isKindOfClass:[NSString class]] && [title isEqualToString:BCT_ROW_TITLE]) return YES;
    return NO;
}

static NSArray *BCTNewSpecifiers(id self, SEL _cmd) {
    NSArray *orig = BCTOrigSpecifiers
        ? ((NSArray *(*)(id, SEL))BCTOrigSpecifiers)(self, _cmd) : nil;
    if (![orig isKindOfClass:[NSArray class]]) return orig;
    NSMutableArray *arr = [orig mutableCopy];
    for (PSSpecifier *s in arr) if (BCTIsMyRow(s)) return arr;
    NSInteger at = -1;
    for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
        PSSpecifier *s = arr[i];
        if ([s isKindOfClass:[PSSpecifier class]] &&
            [[s identifier] isEqualToString:@"BATTERY_HEALTH"]) { at = i + 1; break; }
    }
    if (at >= 0 && at <= (NSInteger)arr.count) {
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:BCT_ROW_TITLE
                                                         target:self set:NULL get:NULL
                                                         detail:nil cell:PSLinkCell edit:nil];
        [row setProperty:BCT_ROW_TITLE forKey:@"title"];
        [row setProperty:BCT_ROW_ID forKey:@"identifier"];
        [row setTarget:self];
        [row setProperty:BCT_ACTION forKey:@"action"];
        [row setProperty:@YES forKey:@"enabled"];
        [row setProperty:@"BCTCycleTableController" forKey:@"detail"];
        [arr insertObject:row atIndex:at];
        BCTWriteDebug([NSString stringWithFormat:@"DS-SPEC inserted at %ld", (long)at]);
    }
    return arr;
}

static void BCTNewDidSelect(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    NSString *txt = @"";
    @try {
        UITableViewCell *cell = [tv cellForRowAtIndexPath:ip];
        txt = cell.textLabel.text ?: @"";
    } @catch (NSException *e) { txt = @""; }
    NSString *sid = @"";
    @try {
        PSSpecifier *sp = nil;
        if ([self respondsToSelector:@selector(specifierAtIndexPath:)]) {
            sp = [(PSListController *)self specifierAtIndexPath:ip];
        } else if ([self respondsToSelector:@selector(specifierForIndexPath:)]) {
            sp = [(PSListController *)self specifierForIndexPath:ip];
        }
        if ([sp isKindOfClass:[PSSpecifier class]]) sid = [sp identifier] ?: @"";
    } @catch (NSException *e) { sid = @""; }
    BCTWriteDebug([NSString stringWithFormat:@"DIDSELECT text=%@ id=%@ sec=%ld row=%ld",
                   txt, sid, (long)ip.section, (long)ip.row]);
    BOOL mine = [sid isEqualToString:BCT_ROW_ID] || [txt isEqualToString:BCT_ROW_TITLE];
    if (mine) {
        BCTWriteDebug(@"DIDSELECT matched -> push");
        @try {
            BCTCycleTableController *vc = [[BCTCycleTableController alloc] init];
            UINavigationController *nav = [(UIViewController *)self navigationController];
            if (nav) [nav pushViewController:vc animated:YES];
            else     [(PSListController *)self pushController:vc];
            BCTWriteDebug(@"PUSH done");
        } @catch (NSException *e) {
            BCTWriteDebug([NSString stringWithFormat:@"PUSH ERROR: %@", e]);
        }
        return;
    }
    if (BCTOrigDidSelect) {
        ((void (*)(id, SEL, id, id))BCTOrigDidSelect)(self, _cmd, tv, ip);
    }
}

static void BCTReplaceMethod(Class cls, SEL sel, IMP newIMP, IMP *origOut, const char *types) {
    BOOL own = NO;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; i++) {
        if (sel_isEqual(method_getName(list[i]), sel)) { own = YES; break; }
    }
    free(list);
    if (own) {
        Method m = class_getInstanceMethod(cls, sel);
        *origOut = method_getImplementation(m);
        method_setImplementation(m, newIMP);
    } else {
        Method pm = class_getInstanceMethod(class_getSuperclass(cls), sel);
        *origOut = pm ? method_getImplementation(pm) : NULL;
        class_addMethod(cls, sel, newIMP, types);
    }
}

static void BCTTryInjectBatteryPage(PSListController *ctrl);
static void BCTInsertRowIfNeeded(PSListController *ctrl);

static IMP BCTOrigReloadSpecifiers = NULL;
static void BCTNewReloadSpecifiers(id self, SEL _cmd) {
    if (BCTOrigReloadSpecifiers) ((void (*)(id, SEL))BCTOrigReloadSpecifiers)(self, _cmd);
    // v0.6.6：系统刷新之后「同步」把行并回去。不做 dispatch_after(跨帧)、不调
    // prepareSpecifiersMetadata(全表重刷)——这两者才是切换时间段闪跳的真正根源。
    // 同步插入与系统那次 reload 落在同一帧，肉眼只见最终状态，故不闪；行也保住。
    NSString *cls = NSStringFromClass([self class]);
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return;
    if ([cls isEqualToString:@"BatteryHealthUIController"]) return;
    BCTInsertRowIfNeeded((PSListController *)self);
}

static void BCTInstallDynamicHooks(Class cls) {
    if (!cls) return;
    if (!BCTHooksInstalled) {
        BCTEnsureActionMethod(cls);
        // v0.6.6：不装数据源级 -specifiers hook。实测 iOS 15 电池页 reload 直接
        // 操作内部数据源、不走该 getter；且它会返回含行的临时副本，干扰 insert
        // 路径的去重判断，反而让行消失。行并入统一走 insertContiguousSpecifiers。
        BCTReplaceMethod(cls, @selector(reloadSpecifiers),
                         (IMP)BCTNewReloadSpecifiers, &BCTOrigReloadSpecifiers, "v@:");
        BCTWriteDebug(@"HOOK -reloadSpecifiers installed");
        BCTReplaceMethod(cls, @selector(tableView:didSelectRowAtIndexPath:),
                         (IMP)BCTNewDidSelect, &BCTOrigDidSelect, "v@:@@");
        BCTWriteDebug(@"HOOK -didSelect installed");
        BCTHooksInstalled = (BCTOrigDidSelect != NULL);
        BCTHookedClass = cls;
        BCTWriteDebug([NSString stringWithFormat:@"DYNAMIC HOOKS %@",
                       BCTHooksInstalled ? @"READY" : @"PARTIAL"]);
        return;
    }
    if (cls == BCTHookedClass && BCTOrigDidSelect) {
        Method m = class_getInstanceMethod(cls, @selector(tableView:didSelectRowAtIndexPath:));
        if (m && method_getImplementation(m) != (IMP)BCTNewDidSelect) {
            method_setImplementation(m, (IMP)BCTNewDidSelect);
            BCTWriteDebug(@"RE-INSTALL didSelect");
        }
    }
}

// v0.6.6 纯插入：把「手机亮屏」行并入当前数据源。带重入保护，且不做任何
// reload / prepareSpecifiersMetadata，避免二次全表刷新造成的闪跳。
static void BCTInsertRowIfNeeded(PSListController *ctrl) {
    if (BCTInInject) return;
    BCTInInject = YES;
    @try {
        NSArray *specs = [ctrl specifiers];
        if (![specs isKindOfClass:[NSArray class]]) return;
        for (PSSpecifier *s in specs) if (BCTIsMyRow(s)) return;  // 已在则跳过（幂等）
        NSInteger at = -1;
        for (NSInteger i = 0; i < (NSInteger)specs.count; i++) {
            PSSpecifier *s = specs[i];
            if ([s isKindOfClass:[PSSpecifier class]] &&
                [[s identifier] isEqualToString:@"BATTERY_HEALTH"]) { at = i + 1; break; }
        }
        if (at < 0 || at > (NSInteger)specs.count) return;
        PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:BCT_ROW_TITLE
                                                          target:ctrl set:NULL get:NULL
                                                          detail:nil cell:PSLinkCell edit:nil];
        [row setProperty:BCT_ROW_TITLE forKey:@"title"];
        [row setProperty:BCT_ROW_ID forKey:@"identifier"];
        [row setTarget:ctrl];
        [row setProperty:BCT_ACTION forKey:@"action"];
        [row setProperty:@YES forKey:@"enabled"];
        [row setProperty:@"BCTCycleTableController" forKey:@"detail"];
        if (![ctrl respondsToSelector:@selector(insertContiguousSpecifiers:atIndex:animated:)]) return;
        [ctrl insertContiguousSpecifiers:@[row] atIndex:at animated:NO];
        BCTWriteDebug([NSString stringWithFormat:@"INJECT V0.6.6 at %ld", (long)at]);
    }
    @finally {
        BCTInInject = NO;
    }
}

static void BCTTryInjectBatteryPage(PSListController *ctrl) {
    NSString *cls = NSStringFromClass([ctrl class]);
    if ([cls rangeOfString:@"BatteryUI"].location == NSNotFound) return;
    if ([cls isEqualToString:@"BatteryHealthUIController"]) return;
    // 安装 hook 幂等；行并入走纯插入函数（同步、无二次刷新）。
    BCTInstallDynamicHooks([ctrl class]);
    BCTInsertRowIfNeeded(ctrl);
}

// ================================================================ hook：仅 Preferences 安装
%group BCTPreferences
%hook PSListController
- (void)viewDidLoad {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(didLoad) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(willAppear) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    @try { BCTTryInjectBatteryPage(self); }
    @catch (NSException *e) {
        BCTWriteDebug([NSString stringWithFormat:@"HOOK ERROR(didAppear) %@: %@",
                       NSStringFromClass([self class]), e]);
    }
}
%end
%end

// ================================================================ 入口：按进程分流
%ctor {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        if ([bid isEqualToString:@"com.apple.Preferences"]) {
            %init(BCTPreferences);
            BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTEmbedded v0.6.6 loaded pid=%d bundle=%@ role=UI",
                           getpid(), bid]);
        } else {
            // SpringBoard（及任何非 Preferences 注入目标）：只启动计时引擎
            BCTWriteDebug([NSString stringWithFormat:@"CTOR BCTEmbedded v0.6.6 loaded pid=%d bundle=%@ role=ENGINE",
                           getpid(), bid]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool { [[BCTEngine shared] start]; }
            });
        }
    }
}
