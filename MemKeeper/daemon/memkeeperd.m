/*
 * memkeeperd — root LaunchDaemon for MemKeeper (iOS 15.x, rootless/roothide).
 *
 * 职责：
 *   1. 自保：移除 launchd 给守护进程加上的低 jetsam 上限（SET_JETSAM_TASK_LIMIT=0）。
 *   2. 读取 SpringBoard 插件写出的配置快照（多个候选路径里取最新的一个）。
 *   3. 对被保护的 App 进程调用 memorystatus_control(SET_PRIORITY_PROPERTIES)
 *      把后台 jetsam 优先级从 3 (BACKGROUND) 提到 8/9。
 *   4. 可选：把 kern.memorystatus_available_pages_critical_base 降到 N% 物理内存
 *      （系统默认 4%），系统更晚才开始清理后台；关掉/退出时恢复。
 *   5. 把状态和最近日志写到多个候选路径，供设置界面显示。
 *
 * 仅静态 / CI 校验过；真机行为需安装后验证。
 */
#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>

#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define MK_DAEMON_VERSION @"0.1.0"

/* ---- XNU (xnu-8020, iOS 15) memorystatus_control ---- */
#define MS_CMD_GET_PRIORITY_LIST        1
#define MS_CMD_SET_PRIORITY_PROPERTIES  2
#define MS_CMD_SET_JETSAM_TASK_LIMIT    6

#define JETSAM_PRIORITY_BACKGROUND      3

typedef struct {
    pid_t    pid;
    int32_t  priority;
    uint64_t user_data;
    int32_t  limit;
    uint32_t state;
} ms_priority_entry_t;

typedef struct {
    int32_t  priority;
    uint64_t user_data;
} ms_priority_props_t;

extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags,
                                void *buffer, size_t buffersize);

static NSString * const kCfgName       = @"com.15set.memkeeper.cfg.plist";
static NSString * const kPrefsName     = @"com.15set.memkeeper.plist";
static NSString * const kStatusName    = @"com.15set.memkeeper.status.plist";
static NSString * const kLogName       = @"com.15set.memkeeper.daemon.log";

static const char *kCritBaseSysctl = "kern.memorystatus_available_pages_critical_base";
static const char *kCritEffSysctl  = "kern.memorystatus_available_pages_critical";
static const char *kPressureSysctl = "kern.memorystatus_available_pages_pressure";
static const char *kLevelSysctl    = "kern.memorystatus_level";
static const char *kVmPressureSysctl = "kern.memorystatus_vm_pressure_level";
static const char *kFreePagesSysctl   = "vm.page_free_count";
static const char *kPurgeableSysctl   = "vm.page_purgeable_count";

static NSMutableArray<NSString *> *gLog = nil;
static NSDate *gStart = nil;
static volatile sig_atomic_t gStop = 0;

static uint64_t gPages = 0;
static long gPageSize = 16384;
static int gDefBase = 0;            /* 内核默认 4% */
static int gOrigBase = -1;          /* 改动前的 critical_base（用于恢复） */
static BOOL gOrigFromPrior = NO;
static BOOL gCritModified = NO;
static NSString *gCfgSource = @"none";
static NSMutableDictionary<NSNumber *, NSNumber *> *gApplied = nil; /* pid -> band */
static NSMutableSet<NSNumber *> *gFailLogged = nil;
static BOOL gLastEnabled = NO;
static NSString *gLastTargets = @"";
static NSTimeInterval gLastListFailLog = 0;

/* ------------------------------------------------------------------ */
#pragma mark - helpers

static NSArray<NSString *> *MKStorageDirs(void) {
    return @[@"/var/mobile/Library/Preferences",
             @"/var/tmp",
             @"/var/jb/var/tmp",
             @"/var/jb/tmp"];
}

static void DLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char ts[16];
    strftime(ts, sizeof(ts), "%H:%M:%S", &tmv);
    NSString *line = [NSString stringWithFormat:@"%s %@", ts, body];
    if (!gLog) gLog = [NSMutableArray array];
    [gLog addObject:line];
    while (gLog.count > 70) [gLog removeObjectAtIndex:0];
}

static int MKSysctlReadInt(const char *name, int *out) {
    size_t sz = sizeof(int);
    int v = 0;
    if (sysctlbyname(name, &v, &sz, NULL, 0) != 0) return -1;
    if (out) *out = v;
    return 0;
}

static int MKSysctlWriteInt(const char *name, int val) {
    int v = val;
    return sysctlbyname(name, NULL, NULL, &v, sizeof(v));
}

/* 读取候选目录里同名文件中最新的一个；同时返回路径和 mtime */
static NSDictionary *MKReadNewestPlist(NSString *name, NSString **outPath, NSTimeInterval *outMtime) {
    NSDictionary *best = nil;
    NSString *bestPath = nil;
    NSTimeInterval bestMtime = 0;
    for (NSString *dir in MKStorageDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) != 0) continue;
        NSTimeInterval mtime = (NSTimeInterval)st.st_mtimespec.tv_sec + (NSTimeInterval)st.st_mtimespec.tv_nsec / 1e9;
        if (best && mtime <= bestMtime) continue;
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![dict isKindOfClass:[NSDictionary class]]) continue;
        best = dict;
        bestPath = path;
        bestMtime = mtime;
    }
    if (outPath) *outPath = bestPath;
    if (outMtime) *outMtime = bestMtime;
    return best;
}

static BOOL MKWriteFileToDirs(NSString *name, NSData *data, int *okCount) {
    int ok = 0;
    for (NSString *dir in MKStorageDirs()) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d", path, (int)getpid()];
        if ([data writeToFile:tmp options:NSDataWritingAtomic error:NULL]) {
            chmod(tmp.fileSystemRepresentation, 0644);
            if (rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) ok++;
        } else {
            unlink(tmp.fileSystemRepresentation);
        }
    }
    if (okCount) *okCount = ok;
    return ok > 0;
}

static int MKCurrentPriority(pid_t pid) {
    int need = memorystatus_control(MS_CMD_GET_PRIORITY_LIST, 0, 0, NULL, 0);
    if (need <= 0) return -9999;
    void *buf = malloc((size_t)need);
    if (!buf) return -9998;
    int got = memorystatus_control(MS_CMD_GET_PRIORITY_LIST, 0, 0, buf, (size_t)need);
    int result = -9997;
    if (got > 0) {
        int n = got / (int)sizeof(ms_priority_entry_t);
        ms_priority_entry_t *ents = (ms_priority_entry_t *)buf;
        for (int i = 0; i < n; i++) {
            if (ents[i].pid == pid) { result = ents[i].priority; break; }
        }
    }
    free(buf);
    return result;
}

static BOOL MKSetPriority(pid_t pid, int band) {
    ms_priority_props_t props;
    memset(&props, 0, sizeof(props));
    props.priority = band;
    props.user_data = 0;
    return memorystatus_control(MS_CMD_SET_PRIORITY_PROPERTIES, pid, 0, &props, sizeof(props)) == 0;
}

/* 把之前被我们抬高的进程放回后台档位（只在它当前仍是抬高后的档位时做） */
static void MKReleasePid(pid_t pid, int band, NSString *bundle) {
    int cur = MKCurrentPriority(pid);
    if (cur < 0) return;                       /* 进程已退出 / 读不到 */
    if (cur >= 10) return;                     /* 已经是前台档，交给系统自己管 */
    if (cur == JETSAM_PRIORITY_BACKGROUND) return;
    if (cur != band && cur > JETSAM_PRIORITY_BACKGROUND) {
        /* 别人改过，不硬压回去 */
        return;
    }
    if (MKSetPriority(pid, JETSAM_PRIORITY_BACKGROUND)) {
        DLog(@"release %@(pid %d) %d -> %d", bundle ?: @"?", pid, cur, JETSAM_PRIORITY_BACKGROUND);
    } else {
        DLog(@"release %@(pid %d) failed errno=%d", bundle ?: @"?", pid, errno);
    }
}

static void MKApplyPriorities(BOOL enabled, int band, NSArray *targets) {
    if (!enabled) {
        if (gApplied.count) {
            NSArray *pids = gApplied.allKeys;
            for (NSNumber *p in pids) MKReleasePid(p.intValue, [gApplied[p] intValue], nil);
            [gApplied removeAllObjects];
        }
        return;
    }

    NSMutableDictionary<NSNumber *, NSString *> *want = [NSMutableDictionary dictionary];
    for (NSDictionary *t in targets) {
        if (![t isKindOfClass:[NSDictionary class]]) continue;
        NSNumber *pidNum = t[@"pid"];
        NSString *bundle = t[@"bundle"];
        if (![pidNum isKindOfClass:[NSNumber class]]) continue;
        pid_t pid = (pid_t)pidNum.intValue;
        if (pid <= 1 || pid == getpid()) continue;
        want[@(pid)] = [bundle isKindOfClass:[NSString class]] ? bundle : @"?";
    }

    /* 不再受保护的进程：放回后台档 */
    NSArray *appliedKeys = gApplied.allKeys;
    for (NSNumber *p in appliedKeys) {
        if (!want[p]) {
            MKReleasePid(p.intValue, [gApplied[p] intValue], nil);
            [gApplied removeObjectForKey:p];
        }
    }

    /* 需要保护的进程：先拿一次 priority list，只对仍处于后台档的进程抬高 */
    int need = memorystatus_control(MS_CMD_GET_PRIORITY_LIST, 0, 0, NULL, 0);
    if (need <= 0) {
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (now - gLastListFailLog > 30) {
            gLastListFailLog = now;
            DLog(@"GET_PRIORITY_LIST failed rc=%d errno=%d (%s)", need, errno, strerror(errno));
        }
        return;
    }
    void *buf = malloc((size_t)need);
    if (!buf) return;
    int got = memorystatus_control(MS_CMD_GET_PRIORITY_LIST, 0, 0, buf, (size_t)need);
    if (got <= 0) { free(buf); return; }
    int n = got / (int)sizeof(ms_priority_entry_t);
    ms_priority_entry_t *ents = (ms_priority_entry_t *)buf;

    for (NSNumber *pidNum in want) {
        pid_t pid = (pid_t)pidNum.intValue;
        NSString *bundle = want[pidNum];
        int cur = -9999;
        for (int i = 0; i < n; i++) {
            if (ents[i].pid == pid) { cur = ents[i].priority; break; }
        }
        if (cur == -9999) continue;             /* 已退出，等下一轮 */
        if (cur >= band) {                      /* 已经够高或已在前台档 */
            [gFailLogged removeObject:pidNum];
            continue;
        }
        if (cur >= 10) continue;                /* 前台档不动 */
        if (MKSetPriority(pid, band)) {
            DLog(@"boost %@(pid %d) %d -> %d", bundle, pid, cur, band);
            gApplied[pidNum] = @(band);
            [gFailLogged removeObject:pidNum];
        } else {
            if (![gFailLogged containsObject:pidNum]) {
                [gFailLogged addObject:pidNum];
                DLog(@"boost %@(pid %d) failed errno=%d (%s)", bundle, pid, errno, strerror(errno));
            }
        }
    }
    free(buf);
}

static void MKApplyCritical(BOOL wantRelax, int percent) {
    int curBase = 0;
    if (MKSysctlReadInt(kCritBaseSysctl, &curBase) != 0) return;

    if (wantRelax) {
        int target = (int)(gPages * (uint64_t)percent / 100);
        if (target <= 0) return;
        if (target < curBase) {
            if (MKSysctlWriteInt(kCritBaseSysctl, target) == 0) {
                gCritModified = YES;
                DLog(@"critical_base: %d -> %d pages (%d%% of %llu)", curBase, target, percent,
                     (unsigned long long)gPages);
            } else {
                DLog(@"critical_base write failed errno=%d (%s)", errno, strerror(errno));
            }
        }
        return;
    }

    /* 关闭或恢复系统默认：只在仍低于原始值时恢复 */
    if (gOrigBase <= 0) return;
    int restore = gOrigFromPrior ? gOrigBase : (gOrigBase > gDefBase ? gOrigBase : gDefBase);
    if (curBase < restore) {
        if (MKSysctlWriteInt(kCritBaseSysctl, restore) == 0) {
            DLog(@"critical_base restored: %d -> %d pages", curBase, restore);
            gCritModified = NO;
        } else {
            DLog(@"critical_base restore failed errno=%d (%s)", errno, strerror(errno));
        }
    } else {
        gCritModified = NO;
    }
}

/* ------------------------------------------------------------------ */
#pragma mark - tick

static void MKTick(void) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;

    NSString *cfgPath = nil;
    NSTimeInterval cfgMtime = 0;
    NSDictionary *snap = MKReadNewestPlist(kCfgName, &cfgPath, &cfgMtime);
    BOOL fromPrefs = NO;
    if (!snap) {
        /* 快照不可读时的兼容路径：直接读偏好文件里的标量设置（没有 pid 列表） */
        NSString *pPath = nil;
        NSTimeInterval pMtime = 0;
        snap = MKReadNewestPlist(kPrefsName, &pPath, &pMtime);
        if (snap) { fromPrefs = YES; cfgPath = pPath; cfgMtime = pMtime; }
    }

    BOOL fresh = snap && (now - cfgMtime) < 20.0;
    NSString *src = snap ? [NSString stringWithFormat:@"%@%@", cfgPath ?: @"?", fresh ? @"" : @" (stale)"] : @"none";
    if (![src isEqualToString:gCfgSource]) {
        gCfgSource = src;
        DLog(@"config source: %@", src);
    }

    BOOL enabled = fresh && [snap[@"enabled"] boolValue];
    int band = 9;
    int critPct = 0;
    NSArray *targets = @[];
    if (fresh) {
        band = [snap[@"band"] intValue] ?: 9;
        if (band < 1) band = 1;
        if (band > 9) band = 9;
        critPct = [snap[@"criticalPercent"] intValue];
        if (critPct < 0) critPct = 0;
        if (critPct > 4) critPct = 4;
        if (fromPrefs) {
            BOOL strong = [snap[@"strongBand"] boolValue];
            band = strong ? 9 : 8;
            targets = @[];
        } else if ([snap[@"pids"] isKindOfClass:[NSArray class]]) {
            targets = snap[@"pids"];
        }
    }

    if (enabled != gLastEnabled) {
        gLastEnabled = enabled;
        DLog(@"state: %@ (band=%d, targets=%lu, criticalPercent=%d)",
             enabled ? @"ENABLED" : @"DISABLED", band, (unsigned long)targets.count, critPct);
    }

    /* 目标摘要变化时记一行日志 */
    NSMutableArray *names = [NSMutableArray array];
    for (NSDictionary *t in targets) {
        if ([t isKindOfClass:[NSDictionary class]] && [t[@"bundle"] isKindOfClass:[NSString class]])
            [names addObject:t[@"bundle"]];
    }
    [names sortUsingSelector:@selector(compare:)];
    NSString *summary = enabled ? [names componentsJoinedByString:@","] : @"";
    if (![summary isEqualToString:gLastTargets]) {
        gLastTargets = summary;
        if (enabled) DLog(@"protected targets (%lu): %@", (unsigned long)names.count,
                          names.count ? summary : @"(none)");
    }

    MKApplyPriorities(enabled, band, targets);

    BOOL wantRelax = enabled && critPct >= 1 && critPct <= 3;
    MKApplyCritical(wantRelax, critPct);

    /* ---------- status ---------- */
    int curBase = 0, critEff = 0, pressure = 0, level = 0, vmLevel = 0, freePages = 0, purgeable = 0;
    MKSysctlReadInt(kCritBaseSysctl, &curBase);
    MKSysctlReadInt(kCritEffSysctl, &critEff);
    MKSysctlReadInt(kPressureSysctl, &pressure);
    MKSysctlReadInt(kLevelSysctl, &level);
    MKSysctlReadInt(kVmPressureSysctl, &vmLevel);
    MKSysctlReadInt(kFreePagesSysctl, &freePages);
    MKSysctlReadInt(kPurgeableSysctl, &purgeable);

    NSMutableArray *appliedList = [NSMutableArray array];
    for (NSNumber *p in gApplied) {
        [appliedList addObject:[NSString stringWithFormat:@"%d:%d", p.intValue, [gApplied[p] intValue]]];
    }

    NSDictionary *status = @{
        @"version": MK_DAEMON_VERSION,
        @"ts": @(now),
        @"daemonPid": @(getpid()),
        @"uptime": @(now - gStart.timeIntervalSince1970),
        @"cfgSource": gCfgSource,
        @"enabled": @(enabled),
        @"band": @(band),
        @"targetCount": @(targets.count),
        @"appliedCount": @(gApplied.count),
        @"applied": appliedList,
        @"critModified": @(gCritModified),
        @"critOrig": @(gOrigBase > 0 ? gOrigBase : 0),
        @"critDef": @(gDefBase),
        @"critBase": @(curBase),
        @"critEffective": @(critEff),
        @"pressure": @(pressure),
        @"memLevel": @(level),
        @"vmPressureLevel": @(vmLevel),
        @"freeMB": @((long long)(freePages + purgeable) * gPageSize / 1048576),
        @"log": [gLog copy] ?: @[],
    };

    static NSTimeInterval lastWrite = 0;
    static NSString *lastDigest = nil;
    NSString *digest = [NSString stringWithFormat:@"%d/%d/%lu/%d/%d/%d/%d", enabled, band,
                        (unsigned long)targets.count, curBase, gCritModified, level, (int)appliedList.count];
    if (![digest isEqualToString:lastDigest] || now - lastWrite >= 4.0) {
        lastDigest = digest;
        lastWrite = now;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:status
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0 error:NULL];
        if (data) MKWriteFileToDirs(kStatusName, data, NULL);
        NSString *text = [[gLog copy] componentsJoinedByString:@"\n"];
        text = [text stringByAppendingString:@"\n"];
        MKWriteFileToDirs(kLogName, [text dataUsingEncoding:NSUTF8StringEncoding], NULL);
    }
}

static void MKOnSignal(int sig) {
    (void)sig;
    gStop = 1;
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        gStart = [NSDate date];
        gLog = [NSMutableArray array];
        gApplied = [NSMutableDictionary dictionary];
        gFailLogged = [NSMutableSet set];

        signal(SIGPIPE, SIG_IGN);
        signal(SIGTERM, MKOnSignal);
        signal(SIGINT, MKOnSignal);

        /* 自保：launchd 给 rootless 守护进程的低 jetsam 上限会让它被误杀 */
        int selfRc = memorystatus_control(MS_CMD_SET_JETSAM_TASK_LIMIT, getpid(), 0, NULL, 0);
        if (selfRc == 0) {
            DLog(@"self-protect: removed own jetsam cap");
        } else {
            DLog(@"self-protect: FAILED errno=%d (%s) — daemon may be killed under pressure",
                 errno, strerror(errno));
        }

        uint64_t memsize = 0;
        size_t sz = sizeof(memsize);
        if (sysctlbyname("hw.memsize", &memsize, &sz, NULL, 0) != 0) memsize = 0;
        long pgsz = sysconf(_SC_PAGESIZE);
        if (pgsz > 0) gPageSize = (long)pgsz;
        gPages = memsize / (uint64_t)gPageSize;
        gDefBase = (int)(gPages * 4 / 100);

        int curBase = 0;
        MKSysctlReadInt(kCritBaseSysctl, &curBase);
        gOrigBase = curBase;
        gOrigFromPrior = NO;
        NSDictionary *prior = MKReadNewestPlist(kStatusName, NULL, NULL);
        if (prior) {
            if ([prior[@"critModified"] boolValue] && [prior[@"critOrig"] intValue] > 0) {
                gOrigBase = [prior[@"critOrig"] intValue];
                gOrigFromPrior = YES;
            }
            if ([prior[@"critModified"] boolValue]) gCritModified = YES;
        }

        DLog(@"memkeeperd %@ started pid=%d mem=%lluMB pageSize=%ld pages=%llu defBase=%d origBase=%d(prior=%d)",
             MK_DAEMON_VERSION, (int)getpid(), (unsigned long long)(memsize / 1048576), gPageSize,
             (unsigned long long)gPages, gDefBase, gOrigBase, gOrigFromPrior ? 1 : 0);

        while (!gStop) {
            @autoreleasepool {
                MKTick();
            }
            struct timespec ts = { .tv_sec = 2, .tv_nsec = 0 };
            int left = 2;
            while (left > 0 && !gStop) {
                struct timespec rem = {0, 0};
                if (nanosleep(&ts, &rem) == 0) break;
                ts = rem;
                left--;
            }
        }

        /* 退出前把 critical_base 还原，避免卸载/停用后阈值停在放宽值 */
        if (gCritModified) {
            MKApplyCritical(NO, 0);
        }

        DLog(@"memkeeperd exiting");
    }
    return 0;
}
