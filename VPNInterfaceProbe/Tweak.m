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

    VPWrite("\nVPNProbe targeted read-only v2 START\n");
    void *h = dlopen("/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension", RTLD_LAZY | RTLD_LOCAL);
    VPWrite(h ? "NetworkExtension dlopen=ok\n" : "NetworkExtension dlopen=failed\n");

    int total = objc_getClassList(NULL, 0);
    char countLine[128];
    snprintf(countLine, sizeof(countLine), "class-list-count=%d\n", total);
    VPWrite(countLine);
    const char *targets[] = {"NEConfigurationManager", "NEConfiguration", "NEVPNConnection", "NEVPNManager", "NETunnelProviderManager", NULL};
    int hits = 0;
    for (int i = 0; targets[i]; i++) {
        Class cls = objc_getClass(targets[i]);
        char line[256];
        snprintf(line, sizeof(line), "TARGET %s %s\n", targets[i], cls ? "present" : "absent");
        VPWrite(line);
        if (cls) {
            hits++;
            VPListMethods(cls, NO);
            VPListMethods(cls, YES);
        }
    }
    snprintf(countLine, sizeof(countLine), "targeted-hits=%d\nEND\n", hits);
    VPWrite(countLine);
    if (h) dlclose(h);
}
