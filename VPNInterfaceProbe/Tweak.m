#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>
#import <stdio.h>
#import <stdlib.h>

static const char *kLogPath = "/var/mobile/Library/Preferences/com.15set.vpnprobe.log";

static void VPWrite(const char *s) {
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return;
    write(fd, s, strlen(s));
    close(fd);
}

static BOOL VPRelevant(const char *name) {
    if (!name) return NO;
    return strstr(name, "NEConfigurationManager") ||
           strstr(name, "NEConfiguration") ||
           strstr(name, "NEVPNConnection") ||
           strstr(name, "NEVPNManager") ||
           strstr(name, "NETunnelProviderManager");
}

static void VPListMethods(Class cls, BOOL classMethods) {
    Class target = classMethods ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *sel = sel_getName(method_getName(methods[i]));
        if (!sel) continue;
        char line[1024];
        snprintf(line, sizeof(line), "%s %s %s\n",
                 classMethods ? "+" : "-", class_getName(cls), sel);
        VPWrite(line);
    }
    free(methods);
}

__attribute__((constructor)) static void VPNProbeInit(void) {
    static int ran = 0;
    if (__sync_lock_test_and_set(&ran, 1)) return;

    const char *bundle = [[[NSBundle mainBundle] bundleIdentifier] UTF8String];
    if (!bundle || (strcmp(bundle, "com.apple.Preferences") &&
                    strcmp(bundle, "com.apple.springboard"))) return;

    VPWrite("\nVPNProbe read-only v1 START\n");
    void *h = dlopen("/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension", RTLD_LAZY | RTLD_LOCAL);
    VPWrite(h ? "NetworkExtension dlopen=ok\n" : "NetworkExtension dlopen=failed\n");

    int total = objc_getClassList(NULL, 0);
    if (total < 1 || total > 50000) {
        VPWrite("class-list unavailable\nEND\n");
        return;
    }
    Class *classes = (Class *)calloc((size_t)total, sizeof(Class));
    if (!classes) {
        VPWrite("class-list allocation failed\nEND\n");
        return;
    }
    int actual = objc_getClassList(classes, total);
    int hits = 0;
    for (int i = 0; i < actual; i++) {
        const char *name = class_getName(classes[i]);
        if (!VPRelevant(name)) continue;
        hits++;
        char line[512];
        snprintf(line, sizeof(line), "CLASS %s\n", name);
        VPWrite(line);
        VPListMethods(classes[i], NO);
        VPListMethods(classes[i], YES);
    }
    char summary[128];
    snprintf(summary, sizeof(summary), "class-count=%d relevant-classes=%d\nEND\n", actual, hits);
    VPWrite(summary);
    free(classes);
    if (h) dlclose(h);
}
