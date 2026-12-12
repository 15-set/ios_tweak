/*
 * BXBlacklistPrefs.m —— 黑名单页面，编成 Bottom-xPrefs.bundle 的面板可执行文件（BXBLPage）
 *
 * 现场日志（BXEdgeSwipeBack-46/47.log）把前面几条路都判死了：
 *   1) 设置进程没被越狱注入：两份日志里 bundle=com.apple.Preferences 出现 0 次，
 *      所以「主 dylib 运行时 patch 面板」这条路永远挂不上（0.4.16.23 整页空白就是这个原因）。
 *   2) 面板 Root.plist 里用 bundle=BXBlacklistPrefs 跳外部偏好 bundle 也不通：
 *      0.4.16.24 那份顶层入口能打开、0.4.16.25/26 只在面板里挂 bundle 键就报
 *      "There was an error loading the preference bundle for 黑名单: (null)"。
 *
 * 母插件小白条 0.2.71 拆包给出的可用路子是：面板里所有子页（白名单 App、黑名单 App、
 * 视觉返回规则、选择已安装的应用）都只写 detail=类名，不带 bundle 键，类全部定义在
 * Bottom-xPrefs.bundle 自己的可执行文件里。这里就照这条来：
 *   Bottom-xPrefs.bundle/Bottom-xPrefs  —— 原版二进制，一个字节不改；
 *   Bottom-xPrefs.bundle/BXBLPage       —— 本文件编出来的 dylib，链接 @loader_path/Bottom-xPrefs；
 *   Info.plist 的 CFBundleExecutable    —— 改成 BXBLPage，于是面板加载时两份一起进内存，
 *      原版类（BottomxRootListController 等）照旧可用，黑名单类也在同一个 bundle 里。
 * 0.4.16.27 证实这条路本身是对的（日志 v87: blpage image build=0.4.16.27 cls=1，
 * bundle 路径在 roothide 的 .jbroot 目录下：/var/containers/Bundle/Application/
 * Bottom-xPrefs.bundle），但点开就闪退，所以 0.4.16.28 把渲染整段挪出 PSListController，
 * 见下面「页面」一节。表格内容全部自己画，不交给系统的 specifier 渲染。
 *
 * 0.4.16.29：现场日志 apps ls=269 说明 LSApplicationWorkspace 的枚举把 Watch 伴侣包、
 * App Clip、各种 Extension、纯后台组件都算进来了，列表比手机上的 App 数量多一大截。
 * 所以「App 枚举」一节后面加了一层 BXBLAppWorthListing 筛选，只留真正能点进去的 App，
 * 每条被丢掉的都写 v89: drop，汇总写 v89: app filter kept=… dropped=… reasons=…。
 *
 * 0.4.16.30：现场日志 v89: app filter kept=268 raw=269 dropped=1 reasons=伴侣包×1，
 * 加上 sys=0 scan=0，说明上一版的规则几乎没跑——applicationType 只给 System/User 两种值，
 * 路径当时也取不到，凡依赖这两样的规则都直接跳过。现在改成：每个信号都试多个候选
 * getter，路径再用公共 LSCopyApplicationURLsForBundleIdentifier 兜底，只在拿到确凿证据时
 * 才丢；每条保留条目的证据（v90: keep …）和信号可用性计数（v90: signals …）都写进日志，
 * 页面第一组再加「显示全部条目」这一行，筛过头时用户自己能切回去。
 *
 * 0.4.16.31：v90: signals 实测 proxy=269 type=269 pkg=0 icon=0 ext=0 path=269，
 * 也就是说 objectForInfoDictionaryKey: 在这台机器的设置进程里一个键都问不到，
 * 139 条 com.apple 隐藏壳（AAUIViewService、各类 *ViewService、Setup、TrustMe 等）没法靠
 * plist 区分。默认列表因此改吃 SpringBoard 可见集（allVisibleApplications +
 * installedApplications），拿不到东西才退回注册表全量 + 规则；「显示全部条目」＝全量不裁。
 *
 * 不 import <Preferences/...>：构建机上没有 Preferences 的 tbd，只用一份最小
 * @interface 声明拿到 PSListController 这个基类，链接走 -undefined dynamic_lookup。
 */

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <dlfcn.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* ---------- 常量 ---------- */

static NSString *const kBXBLDomain = @"com.colorblack.bottomx";
static NSString *const kBXBLBuild = @"0.4.16.32";
static NSString *const kBXBLNotify = @"com.colorblack.bottomx.settings.changed";
/* 系统 App 分组默认折叠：一屏屏翻太累，先看第三方，要调系统 App 再展开。 */
static const NSUInteger kBXBLSystemPreview = 40;

static BOOL sBXBLExpandSystem = NO;

#pragma mark - 日志

/* 和手势那边共用同一份日志文件，排查时不用两边对照。
 * 写两个路径：沙箱进程只允许其中一个，能写进去哪个就写哪个。 */
static void BXBLLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [blacklist-page] %@\n",
                          [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in @[@"/var/mobile/Library/Preferences/com.colorblack.bottomx.swipeback.log",
                                 @"/var/mobile/Media/BXEdgeSwipeBack.log"]) {
            @try {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (!fh) {
                    [[NSFileManager defaultManager] createFileAtPath:path
                                                            contents:nil attributes:nil];
                    fh = [NSFileHandle fileHandleForWritingAtPath:path];
                }
                if (fh) {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                    [fh closeFile];
                }
            } @catch (NSException *e) { /* 这个路径写不了，试下一个 */ }
        }
    } @catch (NSException *e) { /* ignore */ }
}

#pragma mark - 偏好读写（和主 dylib 的 BXLoadBlockPrefs 同一个域、同一套键）

static NSArray *BXBLReadIDs(NSString *key) {
    id raw = nil;
    @try {
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)kBXBLDomain);
        raw = CFBridgingRelease(v);
    } @catch (NSException *e) { /* ignore */ }
    if (!raw) {
        raw = [[NSUserDefaults standardUserDefaults] persistentDomainForName:kBXBLDomain][key];
    }
    NSMutableArray *out = [NSMutableArray array];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)raw)
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
    } else if ([raw isKindOfClass:[NSSet class]]) {
        for (id item in (NSSet *)raw)
            if ([item isKindOfClass:[NSString class]]) [out addObject:item];
    } else if ([raw isKindOfClass:[NSString class]]) {
        for (NSString *part in [(NSString *)raw
                componentsSeparatedByCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@",;\n "]]) {
            if (part.length) [out addObject:part];
        }
    }
    [out sortUsingSelector:@selector(compare:)];
    return out;
}

static void BXBLWriteIDs(NSString *key, NSArray *ids) {
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)ids,
                                 (__bridge CFStringRef)kBXBLDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)kBXBLDomain);
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"cfprefs write failed %@ %@", key, [e reason] ?: @"?"]);
    }
    @try {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        NSMutableDictionary *d = [[ud persistentDomainForName:kBXBLDomain] mutableCopy]
                              ?: [NSMutableDictionary dictionary];
        d[key] = ids;
        [ud setPersistentDomain:d forName:kBXBLDomain];
        [ud synchronize];
    } @catch (NSException *e) { /* ignore */ }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kBXBLNotify, NULL, NULL, YES);
}

static BOOL BXBLIsSystemBundle(NSString *bid) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return YES;
    return [bid hasPrefix:@"com.apple."];
}

/* 和 Tweak.xm 的 BXComputeBlocked 完全一致的三级判定，
 * 页面显示的状态就是手势实际生效的状态。 */
static BOOL BXBLBlocked(NSString *bid, NSArray *black, NSArray *white) {
    if ([white containsObject:bid]) return NO;
    if ([black containsObject:bid]) return YES;
    return BXBLIsSystemBundle(bid);
}

#pragma mark - App 枚举（四个来源合并去重）

static NSUInteger sBXBLCountLS = 0, sBXBLCountSys = 0, sBXBLCountScan = 0, sBXBLCountURL = 0;
static NSUInteger sBXBLDropTotal = 0;
static NSDictionary *sBXBLScanCache = nil;      /* bid -> @{n:name, p:path}（未过滤） */
static NSArray *sBXBLAppCache = nil;            /* 注册表全量：过滤 + 排序后的列表 */
static NSArray *sBXBLVisibleCache = nil;        /* SpringBoard 可见集：默认用它 */
static NSUInteger sBXBLCountVis = 0, sBXBLCountInst = 0;
static NSMutableDictionary *sBXBLProxyCache = nil;   /* bid -> LSApplicationProxy / NSNull */
static NSMutableDictionary *sBXBLVerdict = nil;      /* bid -> @(0/1) */
static NSMutableDictionary *sBXBLDropWhy = nil;      /* 原因 -> 条数 */
static BOOL sBXBLShowAll = NO;                  /* 页面里可切：把服务/扩展也列出来 */

/* 每个信号在本机到底有没有值，用计数回答，别靠猜。0.4.16.29 就是吃了这个亏：
 * 规则写了一堆，现场 kept=268 raw=269 dropped=1，说明 applicationType 返回 nil、
 * URL 也取不到，凡依赖这两样的规则一条都没执行。 */
static NSUInteger sBXBLSigProxy = 0, sBXBLSigType = 0, sBXBLSigPkg = 0;
static NSUInteger sBXBLSigPath = 0, sBXBLSigIcon = 0, sBXBLSigExt = 0;
static NSUInteger sBXBLSigPlist = 0, sBXBLPlistTried = 0;   /* 直接读 bundle 内 Info.plist */

static Class BXBLClass(NSString *name);

/* 同一个 bundle id 的注册表对象只查一次：判定要问它拿类型、Info.plist 键和路径。 */
static id BXBLProxyFor(NSString *bid) {
    if (!sBXBLProxyCache) sBXBLProxyCache = [NSMutableDictionary dictionary];
    id hit = sBXBLProxyCache[bid];
    if (hit) return hit == (id)[NSNull null] ? nil : hit;
    id proxy = nil;
    Class pc = BXBLClass(@"LSApplicationProxy");
    if (pc) {
        @try {
            proxy = [pc performSelector:@selector(applicationProxyForIdentifier:) withObject:bid];
        } @catch (NSException *e) { proxy = nil; }
    }
    sBXBLProxyCache[bid] = proxy ?: (id)[NSNull null];
    return proxy;
}

/* performSelector 的 selector 不是字面量时 clang 报 -Warc-performSelector-leaks，
 * 在这个构建里是 error，所以这一段单独关诊断（见项目里的 ARC 规则）。 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

static NSString *BXBLProxyValue(id obj, NSString *selName) {
    if (!obj || !selName.length) return nil;
    SEL s = sel_registerName(selName.UTF8String);
    if (![obj respondsToSelector:s]) return nil;
    @try {
        id v = [obj performSelector:s];
        if ([v isKindOfClass:[NSString class]]) return v;
        if ([v respondsToSelector:@selector(path)]) {
            id p = [v performSelector:@selector(path)];
            if ([p isKindOfClass:[NSString class]]) return p;
        }
        if ([v respondsToSelector:@selector(boolValue)]) {
            id s2 = [v respondsToSelector:@selector(stringValue)] ?
                [v performSelector:@selector(stringValue)] : nil;
            if ([s2 isKindOfClass:[NSString class]]) return s2;
        }
    } @catch (NSException *e) { /* 这个类没这个 getter */ }
    return nil;
}

/* 从注册表对象上按一串候选名取第一个拿得到的值（不同系统版本 getter 名字不一样）。 */
static NSString *BXBLFirstValue(id obj, NSArray *selNames) {
    for (NSString *n in selNames) {
        NSString *v = BXBLProxyValue(obj, n);
        if (v.length) return v;
    }
    return nil;
}

#pragma clang diagnostic pop

/* Info.plist 里的键直接问注册表要，不碰磁盘（设置进程沙箱扫不到 /Applications，
 * 日志里 scan=0 就是这个原因）。 */
static id BXBLInfoDictValue(id proxy, NSString *key) {
    if (!proxy) return nil;
    SEL s = sel_registerName("objectForInfoDictionaryKey:");
    if (![proxy respondsToSelector:s]) return nil;
    @try {
        id (*send)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
        id v = send(proxy, s, key);
        return (v && v != (id)[NSNull null]) ? v : nil;
    } @catch (NSException *e) { return nil; }
}

static BOOL BXBLInfoHas(id proxy, NSString *key) {
    return [BXBLInfoDictValue(proxy, key) isKindOfClass:[NSDictionary class]] ||
           [BXBLInfoDictValue(proxy, key) isKindOfClass:[NSArray class]];
}

static BOOL BXBLInfoTrue(id proxy, NSString *key) {
    id v = BXBLInfoDictValue(proxy, key);
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue] != 0;
    if ([v isKindOfClass:[NSString class]]) {
        NSString *t = [v lowercaseString];
        return [t isEqualToString:@"1"] || [t isEqualToString:@"yes"] ||
               [t isEqualToString:@"true"];
    }
    return NO;
}

static NSString *BXBLInfoString(id proxy, NSString *key) {
    id v = BXBLInfoDictValue(proxy, key);
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

/* bundle id 末尾的 .app 里 executablePath 给的是 …/Foo.app/Foo，退到 .app 这一层。 */
static NSString *BXBLTrimToBundle(NSString *p) {
    NSRange r = [p rangeOfString:@".app" options:NSBackwardsSearch];
    if (r.location == NSNotFound) return nil;   /* 拿到的可能是容器目录，不能当 bundle 路径 */
    return [p substringToIndex:r.location + 4];
}

/* 不同系统版本的 getter 名字不一样，按候选顺序试到第一个真能落到 .app 的为止。 */
static NSString *BXBLProxyPath(id proxy) {
    for (NSString *n in @[@"URL", @"bundleURL", @"executablePath",
                          @"bundleContainerPath", @"containerURL"]) {
        NSString *cut = BXBLTrimToBundle(BXBLProxyValue(proxy, n) ?: @"");
        if (cut.length && [cut hasSuffix:@".app"]) return cut;
    }
    return nil;
}

/* 注册表拿不到路径时，用公共 LaunchServices 接口按 bundle id 反查安装位置。 */
static NSString *BXBLPathFromLS(NSString *bid) {
    static void *handle;
    static CFArrayRef (*copyURLs)(CFStringRef, CFErrorRef *);
    static BOOL resolved = NO;
    if (!resolved) {
        resolved = YES;
        handle = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices",
                        RTLD_NOW | RTLD_GLOBAL);
        if (handle) copyURLs = (CFArrayRef (*)(CFStringRef, CFErrorRef *))
            dlsym(handle, "LSCopyApplicationURLsForBundleIdentifier");
    }
    if (!copyURLs) return nil;
    @try {
        CFErrorRef err = NULL;
        CFArrayRef urls = copyURLs((__bridge CFStringRef)bid, &err);
        if (!urls) { if (err) CFRelease(err); return nil; }
        NSString *out = nil;
        if (CFArrayGetCount(urls) > 0) {
            NSURL *u = (__bridge NSURL *)CFArrayGetValueAtIndex(urls, 0);
            if ([u isKindOfClass:[NSURL class]]) out = u.path;
        }
        CFRelease(urls);
        NSString *cut = out.length ? BXBLTrimToBundle(out) : nil;
        return (cut.length && [cut hasSuffix:@".app"]) ? cut : nil;
    } @catch (NSException *e) { return nil; }
}

/* Bundle ID 最后一段是这些词的，都是宿主 App 里的伴侣包，不是独立 App。 */
static BOOL BXBLIdIsCompanion(NSString *bid) {
    static NSSet *tokens;
    if (!tokens) tokens = [NSSet setWithArray:@[
        @"watchkitapp", @"watchapp", @"watchkitextension", @"watchapplication", @"container",
        @"appclip", @"widget", @"widgets", @"widgetextension", @"extension", @"extensions",
        @"appex", @"uiextension", @"avkitextension", @"quicklookup", @"quicklookextension",
        @"previewextension", @"todayextension", @"todaywidget", @"keyboardextension",
        @"datadetector", @"notificationservice", @"notificationcontent", @"notificationaction",
        @"notificationextension", @"shareextension", @"intents", @"intentservice",
        @"intentsextension", @"siriextension", @"siriintent", @"siriintentextension",
        @"fileprovider", @"fileproviderextension", @"dataextension", @"photoeditor",
        @"safariwebapp", @"spotlightsuggestion", @"suggestion", @"xpcservice", @"service",
        @"services", @"daemon", @"agent", @"shell", @"helper", @"background"]];
    NSString *last = [[bid componentsSeparatedByString:@"."] lastObject];
    return last.length ? [tokens containsObject:[last lowercaseString]] : NO;
}

/* 结尾是 .app，并且这个 .app 不嵌在另一个 .app 里面（嵌在里面的是扩展/伴侣包）。 */
static BOOL BXBLPathTopApp(NSString *p) {
    if (![p isKindOfClass:[NSString class]] || !p.length) return NO;
    NSRange last = [p rangeOfString:@".app" options:NSBackwardsSearch];
    if (last.location == NSNotFound || last.location + last.length != p.length) return NO;
    return [[p substringToIndex:last.location] rangeOfString:@".app/"].location == NSNotFound;
}

/* com.apple.* 只有装在这些目录的才是用户会点进去的界面；/System/Library/** 底下那些
 * .app 是界面壳和工具。com.apple 之外不裁这条，免得把巨魔 / TrollStore 侧载的 App 误删。 */
static BOOL BXBLSystemPathUserFacing(NSString *p) {
    static NSArray *dirs;
    if (!dirs) dirs = @[@"/Applications/", @"/System/Applications/",
                        @"/var/jb/Applications/", @"/private/var/jb/Applications/",
                        @"/var/containers/Bundle/Application/",
                        @"/private/var/containers/Bundle/Application/",
                        @"/var/containers/Shared/SystemApp/", @"/private/preboot/",
                        @"/System/Library/CoreServices/", @"/System/Library/Input Methods/"];
    for (NSString *d in dirs) if ([p containsString:d]) return YES;
    return NO;
}

/* 0.4.16.32：这台机器的注册表问不到任何 Info.plist 键，那就只剩两类信号可靠——
 * 一是 Apple 隐藏壳在 bundle id 末段和 .app 名字里自带的身份词，二是拿到路径后直接读
 * bundle 里的 Info.plist。前者拿现场 268 条实测过：砍掉 139 条 com.apple 里的 87 条壳
 * （各类 *ViewService / *UIService / Setup / TrustMe / PreBoard / PaperBoard / Jellyfish /
 * Spotlight / Magnifier / *RemoteUI 等），剩下 52 条基本都是桌面上真有的 App。
 * 这套词只对 com.apple. 生效，免得误伤 workbuddy 这类正常侧载 App。 */
static BOOL BXBLAppleShellByName(NSString *bid, NSString *path) {
    static NSArray *toks;
    if (!toks) toks = @[@"service", @"uiservice", @"viewservice", @"remoteui", @"trampoline",
                        @"container", @"wrapper", @"dialog", @"picker", @"setup", @"demo",
                        @"diagnostic", @"board", @"jellyfish", @"trustme", @"icq", @"replayer",
                        @"preview", @"magnifier", @"filter", @"splash", @"wallpaper", @"scanner",
                        @"compose", @"banner", @"recognition", @"auth", @"buddy", @"launcher",
                        @"calibration", @"permission", @"sharing", @"sticker", @"funcamera",
                        @"sheet", @"webapp", @"chat", @"carrier", @"activation", @"font",
                        @"secure", @"translate", @"siri", @"web", @"activity", @"appsettings",
                        @"bridge", @"alert", @"helper", @"quota", @"unlock", @"lockscreen",
                        @"spotlight", @"ftminternal", @"hashtag", @"carplay"];
    /* 两个候选串都得是真的 NSString：nil 上调 rangeOfString: 返回 {0,0}，
     * 会被当成命中，把没路径的条目全裁掉。 */
    NSString *leaf = path.length ?
        [[[path lastPathComponent] stringByDeletingPathExtension] lowercaseString] : @"";
    NSString *last = [[bid componentsSeparatedByString:@"."] lastObject] ?: @"";
    if (![last isKindOfClass:[NSString class]]) last = @"";
    last = [last lowercaseString];
    for (NSString *t in toks)
        if ([last rangeOfString:t].location != NSNotFound ||
            [leaf rangeOfString:t].location != NSNotFound) return YES;
    return NO;
}

/* 注册表问不到的键，从磁盘上那份 Info.plist 拿：读得到就有 SBAppTags / LSUIElement /
 * CFBundlePackageType 这些决定性证据；读不到计数会显示 0，规则自动退回上一套命名判定。 */
static NSDictionary *BXBLPlistAt(NSString *path) {
    if (!path.length) return nil;
    static NSMutableDictionary *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    id hit = cache[path];
    if (hit) return hit == (id)[NSNull null] ? nil : hit;
    NSDictionary *d = nil;
    sBXBLPlistTried++;
    @try {
        d = [NSDictionary dictionaryWithContentsOfFile:
                [path stringByAppendingPathComponent:@"Info.plist"]];
    } @catch (NSException *e) { d = nil; }
    if (![d isKindOfClass:[NSDictionary class]]) d = nil;
    if (d) sBXBLSigPlist++;
    cache[path] = d ?: (id)[NSNull null];
    return d;
}

static BOOL BXBLPlistHiddenByTags(NSDictionary *d) {
    id tags = d[@"SBAppTags"];
    if (![tags isKindOfClass:[NSArray class]]) return NO;
    for (id t in (NSArray *)tags)
        if ([t isKindOfClass:[NSString class]] &&
            [[t lowercaseString] isEqualToString:@"hidden"]) return YES;
    return NO;
}

static BOOL BXBLPlistNoUI(NSDictionary *d) {
    id v = d[@"LSUIElement"] ?: d[@"LSBackgroundOnly"];
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue] != 0;
    if ([v isKindOfClass:[NSString class]]) return [[v lowercaseString] isEqualToString:@"1"];
    return NO;
}

static void BXBLNoteDrop(NSString *bid, NSString *why) {
    sBXBLDropTotal++;
    if (!sBXBLDropWhy) sBXBLDropWhy = [NSMutableDictionary dictionary];
    NSString *key = [why ?: @"?" substringToIndex:MIN((NSUInteger)24, (why ?: @"?").length)];
    sBXBLDropWhy[key] = @([sBXBLDropWhy[key] integerValue] + 1);
    /* 一次枚举可能丢掉上百条，日志只记前 80 条，够对照规则又不会刷屏。 */
    if (sBXBLDropTotal <= 80)
        BXBLLog([NSString stringWithFormat:@"v90: drop %@ (%@)", bid, why ?: @"?"]);
}

/* 判定一条到底算不算「能点进去的 App」。原则：只在拿到确凿证据时才丢，
 * 信号缺失一律保留，避免把巨魔 / TrollStore 侧载的 App 误删。 */
static BOOL BXBLAppWorthListing(NSString *bid, NSString *name, NSString *path) {
    if (sBXBLShowAll) return YES;
    if (!sBXBLVerdict) sBXBLVerdict = [NSMutableDictionary dictionary];
    NSNumber *known = sBXBLVerdict[bid];
    if (known) return known.boolValue;

    id proxy = BXBLProxyFor(bid);
    NSString *ptype = nil, *pkg = nil, *plat = nil;
    BOOL ext = NO, watch = NO, nosign = NO, icon = NO, bg = NO;
    if (proxy) {
        sBXBLSigProxy++;
        /* 只试返回对象类型的 getter：internalApplicationType 是整数，取来当 id 用会炸。 */
        ptype = BXBLFirstValue(proxy, @[@"applicationType", @"itemType", @"packageType"]);
        if (ptype.length) sBXBLSigType++;
        pkg = BXBLInfoString(proxy, @"CFBundlePackageType");
        if (pkg.length) sBXBLSigPkg++;
        plat = BXBLInfoString(proxy, @"DTPlatformName");
        bg = BXBLInfoTrue(proxy, @"LSBackgroundOnly") || BXBLInfoTrue(proxy, @"LSUIElement");
        ext = BXBLInfoHas(proxy, @"NSExtension");
        if (ext) sBXBLSigExt++;
        watch = BXBLInfoString(proxy, @"WKCompanionAppBundleIdentifier").length > 0 ||
                BXBLInfoString(proxy, @"WKBundleIdentifier").length > 0;
        icon = BXBLInfoHas(proxy, @"CFBundleIcons") || BXBLInfoHas(proxy, @"CFBundleIconFiles") ||
               BXBLInfoString(proxy, @"CFBundleIconName").length > 0 ||
               BXBLInfoString(proxy, @"CFBundleIconFile").length > 0;
        if (icon) sBXBLSigIcon++;
        nosign = !pkg.length && !icon && !ext &&
                 (BXBLInfoString(proxy, @"CFBundleName").length > 0 ||
                  BXBLInfoString(proxy, @"DTPlatformName").length > 0 ||
                  BXBLInfoString(proxy, @"CFBundleShortVersionString").length > 0);
    }
    if (![path isKindOfClass:[NSString class]] || !path.length) path = BXBLProxyPath(proxy);
    if (!path.length) path = BXBLPathFromLS(bid);
    if (path.length) sBXBLSigPath++;
    NSDictionary *plist = BXBLPlistAt(path);
    BOOL apple = [bid hasPrefix:@"com.apple."];

    BOOL keep = YES;
    NSString *why = nil;
    do {
        if (BXBLIdIsCompanion(bid)) { keep = NO; why = @"伴侣包/扩展后缀"; break; }
        if (ptype.length) {
            static NSSet *bad;
            if (!bad) bad = [NSSet setWithArray:@[@"daemon", @"agent", @"inapplication",
                                                  @"placeholder", @"extension", @"framework",
                                                  @"bundle", @"xpcservice", @"watchapp",
                                                  @"watchkitapp", @"appclip", @"applicationextension",
                                                  @"uicatalog", @"unknown"]];
            if ([bad containsObject:[ptype lowercaseString]]) {
                keep = NO; why = [NSString stringWithFormat:@"注册表类型:%@", ptype]; break;
            }
        }
        if (ext) { keep = NO; why = @"声明了NSExtension"; break; }
        if (watch) { keep = NO; why = @"Watch配套包"; break; }
        if (bg) { keep = NO; why = @"声明了无界面"; break; }
        if (pkg.length && [pkg caseInsensitiveCompare:@"APPL"] != NSOrderedSame) {
            keep = NO; why = [NSString stringWithFormat:@"包类型%@", pkg]; break;
        }
        if ([plat isEqualToString:@"watchos"]) { keep = NO; why = @"watchOS包"; break; }
        if (plist) {
            if (BXBLPlistHiddenByTags(plist)) { keep = NO; why = @"SBAppTags=hidden"; break; }
            if (BXBLPlistNoUI(plist)) { keep = NO; why = @"plist声明无界面"; break; }
            NSString *pk2 = [plist[@"CFBundlePackageType"] isKindOfClass:[NSString class]] ?
                plist[@"CFBundlePackageType"] : nil;
            if (pk2.length && [pk2 caseInsensitiveCompare:@"APPL"] != NSOrderedSame) {
                keep = NO; why = [NSString stringWithFormat:@"plist包类型%@", pk2]; break;
            }
            if ([plist[@"DTPlatformName"] isEqualToString:@"watchos"]) {
                keep = NO; why = @"plist是watchOS"; break;
            }
        }
        if (apple && BXBLAppleShellByName(bid, path)) { keep = NO; why = @"系统服务壳命名"; break; }
        if (path.length) {
            NSString *leaf = [path lastPathComponent];
            if (![leaf hasSuffix:@".app"]) { keep = NO; why = @"路径不是.app"; break; }
            if (!BXBLPathTopApp(path)) { keep = NO; why = @"内嵌在别的App里"; break; }
        }
        if ([bid hasPrefix:@"com.apple."]) {
            if (path.length && !BXBLSystemPathUserFacing(path)) {
                keep = NO; why = @"系统内部件"; break;
            }
            if ([name isEqualToString:bid]) { keep = NO; why = @"系统项且无显示名"; break; }
        }
        /* 没图标又没包类型信息，多半是注册表里的挂靠条目；只对 com.apple. 裁这条。 */
        if (nosign && apple) { keep = NO; why = @"无包类型且无图标"; break; }
    } while (0);

    sBXBLVerdict[bid] = @(keep);
    if (!keep) {
        BXBLNoteDrop(bid, why);
    } else if (apple && sBXBLVerdict.count <= 320) {
        /* 系统那组保留下来的都留证据，方便核对是不是还有壳漏网。 */
        NSString *leaf = [[path lastPathComponent] stringByDeletingPathExtension];
        BXBLLog([NSString stringWithFormat:@"v92: apple-keep %@ leaf=%@ plist=%d",
                 bid, leaf ?: @"-", plist != nil]);
    } else if (sBXBLVerdict.count <= 320) {
        /* 留下被保留条目的证据：漏删时直接看是哪几个信号没给值。 */
        NSString *shortPath = path.length > 46 ? [path substringFromIndex:path.length - 46] : path;
        BXBLLog([NSString stringWithFormat:@"v90: keep %@ pkg=%@ type=%@ icon=%d ext=%d bg=%d path=%@",
                 bid, pkg ?: @"-", ptype ?: @"-", icon, ext, bg, shortPath ?: @"-"]);
    }
    return keep;
}

static void BXBLClearAppCache(void) {
    sBXBLScanCache = nil;
    sBXBLAppCache = nil;
    sBXBLVisibleCache = nil;
    sBXBLProxyCache = nil;
    sBXBLVerdict = nil;
    sBXBLDropWhy = nil;
    sBXBLDropTotal = 0;
    sBXBLSigProxy = sBXBLSigType = sBXBLSigPkg = 0;
    sBXBLSigPath = sBXBLSigIcon = sBXBLSigExt = 0;
    sBXBLSigPlist = sBXBLPlistTried = 0;
}

/* 切换「只显示 App / 显示全部条目」时只清判定结果，枚举与代理缓存留着，避免重新查注册表。 */
static void BXBLClearVerdicts(void) {
    sBXBLAppCache = nil;
    sBXBLVisibleCache = nil;
    sBXBLVerdict = nil;
    sBXBLDropWhy = nil;
    sBXBLDropTotal = 0;
}

static void BXBLAddApp(NSMutableDictionary *byId, NSString *bid, NSString *name, NSString *path) {
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) return;
    if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bid;
    if (byId[bid]) return;
    if (!BXBLAppWorthListing(bid, name, path)) return;
    byId[bid] = name;
}

static void BXBLAddFromPaths(NSMutableDictionary *found, NSFileManager *fm, NSString *root) {
    NSArray *first = [fm contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *name in first) {
        NSString *p = [root stringByAppendingPathComponent:name];
        NSMutableArray *apps = [NSMutableArray array];
        if ([[name pathExtension] isEqualToString:@"app"]) {
            [apps addObject:p];
        } else {
            for (NSString *n2 in [fm contentsOfDirectoryAtPath:p error:NULL]) {
                if ([[n2 pathExtension] isEqualToString:@"app"]) {
                    [apps addObject:[p stringByAppendingPathComponent:n2]];
                }
            }
        }
        for (NSString *dir in apps) {
            @try {
                NSDictionary *info = [NSDictionary
                    dictionaryWithContentsOfFile:[dir stringByAppendingPathComponent:@"Info.plist"]];
                if (![info isKindOfClass:[NSDictionary class]]) continue;
                NSString *bid = info[@"CFBundleIdentifier"];
                if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
                if (found[bid]) continue;
                NSString *disp = info[@"CFBundleDisplayName"];
                if (![disp isKindOfClass:[NSString class]] || disp.length == 0)
                    disp = info[@"CFBundleName"];
                /* 这里只记录，不做筛选：判定统一在 BXBLAddApp 里，缓存保持与规则无关。 */
                found[bid] = @{ @"n": disp ?: @"", @"p": dir };
            } @catch (NSException *e) { /* 这个 bundle 跳过 */ }
        }
    }
}

static NSDictionary *BXBLBundleDirScan(void) {
    if (sBXBLScanCache) return sBXBLScanCache;
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *root in @[@"/Applications", @"/var/jb/Applications",
                             @"/var/containers/Bundle/Application",
                             @"/private/var/containers/Bundle/Application",
                             @"/var/jb/Containers/Bundle/Application"]) {
        @try {
            NSUInteger before = found.count;
            BXBLAddFromPaths(found, fm, root);
            (void)before;
        } @catch (NSException *e) { /* 沙箱读不到，正常 */ }
    }
    sBXBLScanCache = found;
    return found;
}

/* 黑名单页跑在「设置」进程里，而设置默认并没有加载 LaunchServices 的私有类：
 * objc_getClass("LSApplicationWorkspace") 直接返回 nil，于是 App 列表整个是空的
 * （用户反馈：页面能打开，但一个 App 都不列）。先把框架 dlopen 进来再取类。 */
static Class BXBLClass(NSString *name) {
    Class cls = objc_getClass(name.UTF8String);
    if (cls) return cls;
    static const char *kFrameworks[] = {
        "/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
        "/System/Library/PrivateFrameworks/CoreServicesInternal.framework/CoreServicesInternal",
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/LaunchServices",
        "/System/Library/Frameworks/CoreServices.framework/CoreServices",
    };
    for (NSUInteger i = 0; i < sizeof(kFrameworks) / sizeof(kFrameworks[0]); i++) {
        if (!dlopen(kFrameworks[i], RTLD_NOW | RTLD_GLOBAL)) continue;
        cls = objc_getClass(name.UTF8String);
        if (cls) break;
    }
    return cls;
}

static void BXBLEnsureLaunchServices(void) {
    static BOOL sDone = NO;
    if (sDone) return;
    sDone = YES;
    BOOL ws = BXBLClass(@"LSApplicationWorkspace") != Nil;
    BOOL proxy = BXBLClass(@"LSApplicationProxy") != Nil;
    BXBLLog([NSString stringWithFormat:@"ls ready ws=%d proxy=%d", ws, proxy]);
}

/* 兜底：公共 LaunchServices 接口拿到全部 App 的 bundle URL，逐个读 Info.plist。
 * 注册表那条路彻底不通（类拿不到 / 返回空）时才用，正常情况一次都不走。 */
static void BXBLAddViaLSUrls(NSMutableDictionary *byId) {
    void *handle = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices",
                          RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        BXBLLog([NSString stringWithFormat:@"lsurl dlopen fail %s",
                 dlerror() ? dlerror() : "?"]);
        return;
    }
    CFArrayRef (*copyURLs)(void) =
        (CFArrayRef (*)(void))dlsym(handle, "LSCopyAllApplicationURLs");
    if (!copyURLs) {
        BXBLLog(@"lsurl symbol missing");
        return;
    }
    CFArrayRef urls = copyURLs();
    if (!urls) {
        BXBLLog(@"lsurl null");
        return;
    }
    CFIndex n = CFArrayGetCount(urls);
    for (CFIndex i = 0; i < n; i++) {
        NSURL *u = (__bridge NSURL *)CFArrayGetValueAtIndex(urls, i);
        if (![u isKindOfClass:[NSURL class]]) continue;
        @try {
            NSBundle *bundle = [NSBundle bundleWithURL:u];
            NSDictionary *info = [bundle infoDictionary];
            NSString *disp = info[@"CFBundleDisplayName"];
            if (![disp isKindOfClass:[NSString class]] || disp.length == 0)
                disp = info[@"CFBundleName"];
            BXBLAddApp(byId, [bundle bundleIdentifier], disp, u.path);
        } @catch (NSException *e) { /* 这个 bundle 跳过 */ }
    }
    CFRelease(urls);
    sBXBLCountURL = byId.count;
    BXBLLog([NSString stringWithFormat:@"lsurl count=%ld total=%lu",
             (long)n, (unsigned long)byId.count]);
}

static NSArray *BXBLAppsAll(void) {
    /* 枚举 + 判定结果整份缓存：搜索时每敲一个字都会重建列表，不缓存就得反复查注册表。
     * 页面第一组的「刷新列表」会清掉它，新装 App 点一下就能看到。 */
    if (sBXBLAppCache) return sBXBLAppCache;
    BXBLEnsureLaunchServices();
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    @try {
        Class wsClass = BXBLClass(@"LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        for (id app in [ws performSelector:@selector(allApplications)]) {
            @try {
                NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                NSString *name = nil;
                @try { name = [app performSelector:@selector(localizedName)]; }
                @catch (NSException *e) { /* ignore */ }
                BXBLAddApp(byId, bid, name, BXBLProxyPath(app));
            } @catch (NSException *e) { /* ignore */ }
        }
        if ([ws respondsToSelector:@selector(allVisibleApplications)]) {
            @try {
                for (id app in [ws performSelector:@selector(allVisibleApplications)]) {
                    @try {
                        NSString *bid = [app performSelector:@selector(bundleIdentifier)];
                        NSString *name = nil;
                        @try { name = [app performSelector:@selector(localizedName)]; }
                        @catch (NSException *e) { /* ignore */ }
                        BXBLAddApp(byId, bid, name, BXBLProxyPath(app));
                    } @catch (NSException *e) { /* ignore */ }
                }
            } @catch (NSException *e) { /* 该系统版本没有此接口 */ }
        }
        sBXBLCountLS = byId.count;

        Class proxyClass = BXBLClass(@"LSApplicationProxy");
        if ([ws respondsToSelector:@selector(systemApplications)]) {
            @try {
                for (NSString *bid in [ws performSelector:@selector(systemApplications)]) {
                    if (![bid isKindOfClass:[NSString class]]) continue;
                    NSString *name = nil;
                    NSString *path = nil;
                    @try {
                        id proxy = [proxyClass
                            performSelector:@selector(applicationProxyForIdentifier:)
                                 withObject:bid];
                        name = [proxy performSelector:@selector(localizedName)];
                        path = BXBLProxyPath(proxy);
                    } @catch (NSException *e) { /* ignore */ }
                    BXBLAddApp(byId, bid, name, path);
                }
            } @catch (NSException *e) { /* ignore */ }
        }
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"enumerate error %@", [e reason] ?: @"?"]);
    }
    NSUInteger afterLS = byId.count;
    if (afterLS == 0) {
        /* 注册表 / 系统接口一条都没拿到：走公共 LaunchServices 兜底。 */
        BXBLAddViaLSUrls(byId);
        afterLS = byId.count;
    }
    NSDictionary *scanned = BXBLBundleDirScan();
    NSUInteger beforeScan = byId.count;
    for (NSString *bid in scanned) {
        NSDictionary *e = scanned[bid];
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        BXBLAddApp(byId, bid, e[@"n"], e[@"p"]);
    }
    sBXBLCountSys = afterLS > sBXBLCountLS ? afterLS - sBXBLCountLS : 0;
    sBXBLCountScan = byId.count > beforeScan ? byId.count - beforeScan : 0;

    NSMutableArray *reasons = [NSMutableArray array];
    for (NSString *k in sBXBLDropWhy)
        [reasons addObject:[NSString stringWithFormat:@"%@×%@", k, sBXBLDropWhy[k]]];
    [reasons sortUsingSelector:@selector(compare:)];
    BXBLLog([NSString stringWithFormat:@"v90: signals proxy=%lu type=%lu pkg=%lu path=%lu icon=%lu ext=%lu",
             (unsigned long)sBXBLSigProxy, (unsigned long)sBXBLSigType,
             (unsigned long)sBXBLSigPkg, (unsigned long)sBXBLSigPath,
             (unsigned long)sBXBLSigIcon, (unsigned long)sBXBLSigExt]);
    BXBLLog([NSString stringWithFormat:@"v92: plist readable=%lu of %lu tried",
             (unsigned long)sBXBLSigPlist, (unsigned long)sBXBLPlistTried]);
    BXBLLog([NSString stringWithFormat:@"v90: app filter kept=%lu raw=%lu dropped=%lu showAll=%d reasons=%@ | "
             @"ls=%lu sys=%lu scan=%lu url=%lu",
             (unsigned long)byId.count, (unsigned long)(byId.count + sBXBLDropTotal),
             (unsigned long)sBXBLDropTotal, sBXBLShowAll, [reasons componentsJoinedByString:@" "],
             (unsigned long)sBXBLCountLS, (unsigned long)sBXBLCountSys,
             (unsigned long)sBXBLCountScan, (unsigned long)sBXBLCountURL]);

    NSMutableArray *out = [NSMutableArray array];
    for (NSString *bid in byId) [out addObject:@{ @"id": bid, @"name": byId[bid] }];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    sBXBLAppCache = [out copy];
    return sBXBLAppCache;
}

/* 把一批 LSApplicationProxy 收进字典，返回新增条数。selector 名字是拼出来的，
 * 不是字面量，所以这段单独关 -Warc-performSelector-leaks。 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
static NSUInteger BXBLAddProxies(NSMutableDictionary *byId, id ws, NSString *selName) {
    SEL s = sel_registerName(selName.UTF8String);
    if (![ws respondsToSelector:s]) return 0;
    NSArray *apps = nil;
    @try { apps = [ws performSelector:s]; } @catch (NSException *e) { return 0; }
    if (![apps isKindOfClass:[NSArray class]]) return 0;
    NSUInteger before = byId.count;
    for (id app in apps) {
        @try {
            NSString *bid = [app performSelector:@selector(bundleIdentifier)];
            NSString *name = nil;
            @try { name = [app performSelector:@selector(localizedName)]; }
            @catch (NSException *e) { /* ignore */ }
            BXBLAddApp(byId, bid, name, BXBLProxyPath(app));
        } @catch (NSException *e) { /* ignore */ }
    }
    return byId.count - before;
}
#pragma clang diagnostic pop

/* SpringBoard 认账的「桌面上能点进去的 App」：allVisibleApplications + installedApplications。
 * 现场日志（v90: signals proxy=269 type=269 pkg=0 icon=0 ext=0 path=269）说明这台机器上
 * 注册表只给 System/User 两种 applicationType，Info.plist 的键一个都问不到——那 139 条
 * com.apple 的隐藏壳（AAUIViewService、*ViewService、Setup、TrustMe 这类）没法靠 plist 区分，
 * 只能靠这个接口拿。 */
static NSArray *BXBLVisibleApps(void) {
    if (sBXBLVisibleCache) return sBXBLVisibleCache;
    BXBLEnsureLaunchServices();
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    @try {
        Class wsClass = BXBLClass(@"LSApplicationWorkspace");
        id ws = [wsClass performSelector:@selector(defaultWorkspace)];
        if (ws) {
            sBXBLCountVis = BXBLAddProxies(byId, ws, @"allVisibleApplications");
            sBXBLCountInst = BXBLAddProxies(byId, ws, @"installedApplications");
        }
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"v91: visible enumerate error %@", [e reason] ?: @"?"]);
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *bid in byId) [out addObject:@{ @"id": bid, @"name": byId[bid] }];
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
    }];
    sBXBLVisibleCache = [out copy];
    return sBXBLVisibleCache;
}

/* 默认只用可见集；它要是拿不到东西（接口没有 / 返回空），退回注册表全量 + 规则筛选。
 * 「显示全部条目」打开时直接给全量，一条规则都不裁，保证用户永远能翻到想屏蔽的东西。 */
static NSArray *BXBLInstalledApps(void) {
    if (sBXBLShowAll) {
        NSArray *all = BXBLAppsAll();
        BXBLLog([NSString stringWithFormat:@"v91: sources showAll=1 raw=%lu", (unsigned long)all.count]);
        return all;
    }
    NSArray *vis = BXBLVisibleApps();
    if (vis.count >= 20) {
        BXBLLog([NSString stringWithFormat:@"v91: sources vis=%lu inst=%lu use=可见集(%lu)",
                 (unsigned long)sBXBLCountVis, (unsigned long)sBXBLCountInst,
                 (unsigned long)vis.count]);
        return vis;
    }
    NSArray *all = BXBLAppsAll();
    BXBLLog([NSString stringWithFormat:@"v91: sources vis=%lu inst=%lu 可见集太少(%lu)，退回全量(%lu)",
             (unsigned long)sBXBLCountVis, (unsigned long)sBXBLCountInst,
             (unsigned long)vis.count, (unsigned long)all.count]);
    return all;
}

#pragma mark - 页面（外层只留 PSListController 这个「门牌」，渲染交给内部宿主）

/* 三条现场教训叠在这里，缺一条都会复现老问题：
 * 1) detail 类必须是系统列表基类的后代。0.4.16.25 用 UITableViewController，bundle
 *    本身能加载（二进制、链接、签名和 21/24 逐字段一致），面板却报
 *    "There was an error loading the preference bundle …(null)"——子页面类要过校验。
 * 2) 单元格不能交给系统的 specifier 渲染。0.4.16.24 让系统画，结果整页变成一串大写
 *    分组标题、开关全无（这个进程里 objc_getClass("PSSwitchCell") 是 nil，单元格类型退化成 0 号）。
 * 3) 0.4.16.27 页面类已经加载成功（日志 v87: blpage image build=0.4.16.27 cls=1，
 *    bundle 路径就是 .jbroot-…/Library/PreferenceBundles/Bottom-xPrefs.bundle），
 *    但一点「黑名单」设置进程就闪退：那张表仍挂在 PSListController 自己身上，
 *    它自己实现了 heightForRowAtIndexPath: / specifierForIndexPath: 这类代理方法，
 *    会拿面板 Root.plist 读来的 specifier 数组按「我报的行号」去取元素；第三方 App
 *    有 129 行，下标直接越界抛异常。
 *
 * 0.4.16.28 的做法：PSListController 只当被系统认账的类名。loadView 和 viewDidLoad 都不调
 * super，系统那套 PSListView + specifier 装载根本不发生；列表由一个普通 UIViewController
 * （BXBLPageHost）提供，代理对象不是 PSListController，所以 heightForRowAtIndexPath:
 * 这类系统代理方法一条都不会被调到。 */

@interface PSViewController : UIViewController
@end

@interface PSListController : PSViewController
@end

@interface BXBLPageHost : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate> {
    NSArray *_bxBlack;
    NSArray *_bxWhite;
    NSArray *_bxAll;        /* 搜索过滤后的全部 App */
    NSArray *_bxThird;      /* 第三方（全部列出） */
    NSArray *_bxSysShown;   /* 系统 App 当前列出的部分 */
    NSArray *_bxVisible;    /* _bxThird + _bxSysShown，开关 tag 就是它的下标 */
    NSUInteger _bxSysTotal;
    UISearchBar *_bxSearch;
    UITableView *_bxTable;
}
- (void)bxRebuild;
- (void)bxRefreshLists;
- (NSUInteger)bxRowCount;
@end

@implementation BXBLPageHost

- (void)loadView {
    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)
                                                   style:UITableViewStyleGrouped];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = UITableViewAutomaticDimension;
    tv.estimatedRowHeight = 52;
    tv.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    tv.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.view = tv;
    _bxTable = tv;

    _bxSearch = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    _bxSearch.placeholder = @"搜索 App 名或 Bundle ID";
    _bxSearch.delegate = self;
    [_bxSearch sizeToFit];
    tv.tableHeaderView = _bxSearch;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self bxRebuild];
    BXBLLog([NSString stringWithFormat:@"v88: host ready rows=%lu", (unsigned long)_bxVisible.count]);
}

- (NSUInteger)bxRowCount { return _bxVisible.count; }

- (void)bxRefreshLists {
    /* 从别的 App 切回来时名单可能已被改动，重读一遍再刷新显示。 */
    _bxBlack = BXBLReadIDs(@"UserBlocklist");
    _bxWhite = BXBLReadIDs(@"UserWhitelist");
    if (!_bxAll) [self bxRebuild];
    else [_bxTable reloadData];
}

- (void)bxRebuild {
    @try {
        _bxBlack = BXBLReadIDs(@"UserBlocklist");
        _bxWhite = BXBLReadIDs(@"UserWhitelist");
        NSArray *apps = BXBLInstalledApps();
        NSString *q = _bxSearch.text;
        if (q.length) {
            NSMutableArray *hit = [NSMutableArray array];
            for (NSDictionary *app in apps) {
                if ([app[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [app[@"id"] rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound)
                    [hit addObject:app];
            }
            apps = hit;
        }
        _bxAll = apps;

        NSMutableArray *third = [NSMutableArray array];
        NSMutableArray *sys = [NSMutableArray array];
        for (NSDictionary *app in apps) {
            [(BXBLIsSystemBundle(app[@"id"]) ? sys : third) addObject:app];
        }
        _bxSysTotal = sys.count;
        _bxThird = third;
        _bxSysShown = sBXBLExpandSystem ? sys
                      : [sys subarrayWithRange:NSMakeRange(0, MIN(kBXBLSystemPreview, sys.count))];
        NSMutableArray *vis = [NSMutableArray arrayWithArray:third];
        [vis addObjectsFromArray:_bxSysShown];
        _bxVisible = vis;
        [_bxTable reloadData];
        BXBLLog([NSString stringWithFormat:@"page built third=%lu system=%lu shown=%lu black=%lu white=%lu dropped=%lu",
                 (unsigned long)third.count, (unsigned long)sys.count,
                 (unsigned long)_bxSysShown.count, (unsigned long)_bxBlack.count,
                 (unsigned long)_bxWhite.count, (unsigned long)sBXBLDropTotal]);
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"v88: rebuild threw %@ / %@", [e name], [e reason]]);
    }
}

#pragma mark UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 2;
    if (section == 1) return (NSInteger)_bxThird.count;
    return (NSInteger)_bxSysShown.count + (_bxSysTotal ? 1 : 0);
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"这个页面是干什么的";
    if (section == 1) return [NSString stringWithFormat:@"第三方 App（默认启用）· %lu 个",
                              (unsigned long)_bxThird.count];
    return [NSString stringWithFormat:@"系统 App（默认已屏蔽）· %lu 个",
            (unsigned long)_bxSysTotal];
}

- (NSUInteger)bxBlockedNow {
    NSUInteger n = 0;
    for (NSDictionary *app in _bxAll)
        if (BXBLBlocked(app[@"id"], _bxBlack, _bxWhite)) n++;
    return n;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return [NSString stringWithFormat:
            @"开关打开＝把这个 App 加入黑名单，它里面本插件的全部功能（边缘返回、全局返回、原生返回、"
            @"返回动画，以及包里那份横向返回的补丁）立刻停用；关掉恢复。不用重启 App，切回去就生效。"
            @"黑名单存的是 Bundle ID，重签名版和正版 ID 不一样，按你实际装的那一行来关。"
            @"这里默认只列桌面上点得进去的 App（系统内部的 *ViewService、服务壳、Setup 这类不列），"
            @"Watch 伴侣包、App Clip、各种扩展、纯后台组件不列出；上面那一行「显示全部条目」打开后这些也会列出来，"
            @"方便你屏蔽某个被误筛掉的东西。新装 App 点最上面那行刷新，列表会重新筛一遍。页面构建 %@。",
            kBXBLBuild];
    }
    if (section == 1) {
        return @"这些是你自己装的 App（含巨魔 / TrollStore / ipa 侧载）。默认全部启用插件功能，"
               @"要屏蔽哪个就把哪一行右边的开关打开。上面搜索框可以按名字或 Bundle ID 过滤。";
    }
    return [NSString stringWithFormat:
        @"插件默认在所有 com.apple. 开头的系统 App 里不生效。想让某个系统 App 也能滑动返回，"
        @"把那一行开关关掉（关掉＝加入白名单）。这里先列前 %lu 个，点最后一行展开全部。"
        @"当前黑名单 %lu 个、白名单 %lu 个，按名单实际处于屏蔽状态的 App %lu 个。列表来源：桌面可见 %lu 个、"
        @"已安装 %lu 个（全量 %lu 个，其中注册表 %lu、磁盘扫描 %lu，另外筛掉 %lu 条服务/扩展/伴侣包）。"
        @"看到这一行说明页面就是新版 %@，改完开关不用重启，1 秒内生效。",
        (unsigned long)kBXBLSystemPreview, (unsigned long)_bxBlack.count,
        (unsigned long)_bxWhite.count, (unsigned long)[self bxBlockedNow],
        (unsigned long)sBXBLCountVis, (unsigned long)sBXBLCountInst,
        (unsigned long)_bxAll.count, (unsigned long)sBXBLCountLS,
        (unsigned long)sBXBLCountScan, (unsigned long)sBXBLDropTotal, kBXBLBuild];
}

- (UITableViewCell *)bxActionCell:(UITableView *)tv text:(NSString *)text {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"act"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                       reuseIdentifier:@"act"];
    c.textLabel.text = text;
    c.textLabel.textColor = [UIColor systemBlueColor];
    c.textLabel.numberOfLines = 0;
    c.detailTextLabel.text = nil;
    c.accessoryView = nil;
    c.accessoryType = UITableViewCellAccessoryNone;
    return c;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 0) {
        if (ip.row == 0)
            return [self bxActionCell:tv text:@"↻ 刷新列表（新装 App 点这里，不用重启设置）"];
        UITableViewCell *t = [self bxActionCell:tv
            text:sBXBLShowAll ? @"☑ 显示全部条目（含服务、扩展、伴侣包）"
                              : @"☐ 显示全部条目（默认只列能进得去的 App）"];
        t.accessoryType = UITableViewCellAccessoryCheckmark;
        if (!sBXBLShowAll) {
            t.accessoryType = UITableViewCellAccessoryNone;
            t.textLabel.textColor = [UIColor secondaryLabelColor];
        }
        return t;
    }
    BOOL isSys = ip.section == 2;
    NSArray *rows = isSys ? _bxSysShown : _bxThird;
    if (isSys && ip.row == (NSInteger)rows.count) {
        NSString *t = sBXBLExpandSystem
            ? @"▴ 收起系统 App"
            : [NSString stringWithFormat:@"▾ 展开全部 %lu 个系统 App", (unsigned long)_bxSysTotal];
        return [self bxActionCell:tv text:t];
    }
    if (ip.row >= (NSInteger)rows.count) return [self bxActionCell:tv text:@""];
    NSDictionary *app = rows[ip.row];
    NSString *bid = app[@"id"];
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"app"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                       reuseIdentifier:@"app"];
    c.textLabel.text = app[@"name"];
    c.textLabel.numberOfLines = 0;
    c.detailTextLabel.text = bid;
    c.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    c.selectionStyle = UITableViewCellSelectionStyleNone;

    UISwitch *sw = (UISwitch *)c.accessoryView;
    if (![sw isKindOfClass:[UISwitch class]]) sw = [[UISwitch alloc] initWithFrame:CGRectZero];
    [sw removeTarget:self action:@selector(bxSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    NSUInteger base = isSys ? _bxThird.count : 0;
    sw.tag = (NSInteger)(base + (NSUInteger)ip.row);
    [sw setOn:BXBLBlocked(bid, _bxBlack, _bxWhite) animated:NO];
    [sw addTarget:self action:@selector(bxSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    c.accessoryView = sw;
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0) {
        if (ip.row == 0) {
            BXBLClearAppCache();
            BXBLLog(@"manual refresh");
        } else {
            sBXBLShowAll = !sBXBLShowAll;
            BXBLClearVerdicts();
            BXBLLog([NSString stringWithFormat:@"show all switched to %d", sBXBLShowAll]);
        }
        [self bxRebuild];
        return;
    }
    if (ip.section == 2 && ip.row == (NSInteger)_bxSysShown.count && _bxSysTotal) {
        sBXBLExpandSystem = !sBXBLExpandSystem;
        [self bxRebuild];
    }
}

- (void)bxSwitchChanged:(UISwitch *)sw {
    NSUInteger idx = (NSUInteger)sw.tag;
    if (idx >= _bxVisible.count) return;
    NSString *bid = _bxVisible[idx][@"id"];
    if (![bid isKindOfClass:[NSString class]] || !bid.length) return;
    BOOL on = sw.isOn;
    NSMutableArray *black = [_bxBlack mutableCopy] ?: [NSMutableArray array];
    NSMutableArray *white = [_bxWhite mutableCopy] ?: [NSMutableArray array];
    if (on) {
        if (![black containsObject:bid]) [black addObject:bid];
        [white removeObject:bid];
    } else {
        if (![white containsObject:bid]) [white addObject:bid];
        [black removeObject:bid];
    }
    _bxBlack = [black copy];
    _bxWhite = [white copy];
    BXBLWriteIDs(@"UserBlocklist", _bxBlack);
    BXBLWriteIDs(@"UserWhitelist", _bxWhite);
    BXBLLog([NSString stringWithFormat:@"switch %@ -> blocked=%d black=%lu white=%lu",
             bid, on, (unsigned long)_bxBlack.count, (unsigned long)_bxWhite.count]);
    [_bxTable reloadData];
}

#pragma mark UISearchBarDelegate

- (void)searchBar:(UISearchBar *)bar textDidChange:(NSString *)text {
    [self bxRebuild];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)bar { [bar resignFirstResponder]; }

@end

@interface BXBLListController : PSListController {
    BXBLPageHost *_bxHost;
}
@end

@implementation BXBLListController

- (instancetype)init {
    self = [super init];
    return self;
}

/* 入口 plist 带 isController，系统可能用带参构造，一律退回同一个 init。 */
- (instancetype)initWithSpecifier:(id)specifier { return [self init]; }

- (id)bundle { return [NSBundle bundleForClass:[self class]]; }

/* 系统的列表协议一律给空实现兜住：页面不靠 specifier，也不许它去 reload 自己的表。 */
- (NSArray *)specifiers { return @[]; }
- (void)reloadSpecifiers { [_bxHost bxRebuild]; }
- (void)reloadData { [_bxHost bxRebuild]; }

/* 把系统自建那张表从数据源/代理上摘下来，杜绝它按我的行号去取 specifier。 */
- (void)bxDetachStockTable {
    UIView *v = self.isViewLoaded ? self.view : nil;
    if (![v isKindOfClass:[UITableView class]]) return;
    UITableView *tv = (UITableView *)v;
    if (tv.dataSource == (id)self) tv.dataSource = nil;
    if (tv.delegate == (id)self) tv.delegate = nil;
}

/* 关键一步：不给 super 建视图的机会。PSListController 的 loadView 会造一张
 * PSListView 并把 dataSource/delegate 设成自己，那张表一存在，它的
 * heightForRowAtIndexPath:/specifierForIndexPath: 就会按我们报的行号去取
 * specifier 数组（0.4.16.27 的闪退就在这里）。这里直接换成普通容器，
 * 真正的列表由 BXBLPageHost 提供，代理对象不是 PSListController。 */
- (void)loadView {
    CGRect b = [UIScreen mainScreen].bounds;
    UIView *v = [[UIView alloc] initWithFrame:b];
    v.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.view = v;
    BXBLLog(@"v88: container view built without super");
}

- (void)viewDidLoad {
    /* 同样不调 super：它的全部工作就是按 plist 装载 specifier，而我们不用那套。 */
    self.title = [NSString stringWithFormat:@"黑名单 · %@", kBXBLBuild];
    @try {
        UIView *v = self.view;
        [self bxDetachStockTable];
        _bxHost = [[BXBLPageHost alloc] init];
        [self addChildViewController:_bxHost];
        UIView *hv = _bxHost.view;
        hv.frame = v.bounds;
        hv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [v addSubview:hv];
        [_bxHost didMoveToParentViewController:self];
        [_bxHost bxRebuild];
        BXBLLog([NSString stringWithFormat:@"v88: host on top of %@ rows=%lu",
                 NSStringFromClass([v class]), (unsigned long)[_bxHost bxRowCount]]);
    } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"v88: host setup threw %@ / %@", [e name], [e reason]]);
    }
}

- (void)viewDidLayoutSubviews {
    /* 不调 super：转场时只维护自己那张表的尺寸。 */
    UIView *v = self.isViewLoaded ? self.view : nil;
    if (v && _bxHost.view.superview == v) _bxHost.view.frame = v.bounds;
}

- (void)viewWillAppear:(BOOL)animated {
    @try { [super viewWillAppear:animated]; } @catch (NSException *e) {
        BXBLLog([NSString stringWithFormat:@"v88: super viewWillAppear threw %@ / %@",
                 [e name], [e reason]]);
    }
    /* 系统的列表基类会在 willAppear 里把自己重新设成数据源，这里再摘一次。 */
    [self bxDetachStockTable];
    [_bxHost bxRefreshLists];
}

@end


__attribute__((constructor)) static void BXBLInit(void) {
    @autoreleasepool {
        Class cls = objc_getClass("BXBLListController");
        NSString *path = cls ? [NSBundle bundleForClass:cls].bundlePath : @"(class not found)";
        BXBLLog([NSString stringWithFormat:@"v87: blpage image build=%@ pid=%d cls=%d bundle=%@",
                 kBXBLBuild, (int)getpid(), cls != Nil, path]);
    }
}

#pragma clang diagnostic pop
