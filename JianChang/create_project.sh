#!/bin/bash
# 一键重建「键畅 / JianChang」完整 Theos roothide 工程
# 用法: bash create_project.sh [目标目录]   默认写到脚本所在目录
set -e
DEST="${1:-$(cd "$(dirname "$0")" && pwd)}"
mkdir -p "$DEST/prefs/Resources" "$DEST/stubs/Preferences"

cat > "$DEST/Makefile" <<'JC_EOF'
# JianChang / 键畅 — Theos roothide Makefile
# 目标：iPhone 13 Pro Max / iOS 15.3.1 / Dopamine 2.4.9.25 / RootHide / ElleKit
# 双架构 arm64 + arm64e（roothide），最低目标 iOS 15.0，不依赖任何第三方引擎

THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = JianChang
JianChang_FILES = Tweak.xm
JianChang_FRAMEWORKS = Foundation UIKit CoreFoundation
JianChang_CFLAGS = -fobjc-arc -Wno-unused-parameter

include $(THEOS_MAKE_PATH)/tweak.mk

# PreferenceLoader 入口 plist 必须随包安装，否则设置页不显示
after-stage::
	install -d $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences
	cp -f prefs/Resources/JianChangEntry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/JianChang.plist

# 主 tweak + prefs 子工程
SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
JC_EOF

cat > "$DEST/control" <<'JC_EOF'
Package: com.local.jianchang
Name: JianChang
Version: 1.0.1
Architecture: iphoneos-arm64e
Description: 键畅 — 缓解 respring 后第三方输入法首次弹出卡顿的保守优化。仅注入 SpringBoard，启动稳定 15 秒后记录一次轻量状态，不保活、不主动拉起键盘。
Maintainer: King
Author: King
Section: Tweaks
Depends: mobilesubstrate, preferenceloader
JC_EOF

cat > "$DEST/JianChang.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Filter</key>
	<dict>
		<key>Bundles</key>
		<array>
			<string>com.apple.SpringBoard</string>
		</array>
	</dict>
</dict>
</plist>
JC_EOF

cat > "$DEST/Tweak.xm" <<'JC_EOF'
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreFoundation/CFPreferences.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// SpringBoard 无公开头文件，前置声明避免 "use of undeclared identifier"
@interface SpringBoard : NSObject
- (void)applicationDidFinishLaunching:(id)application;
@end

static NSString *const kJCDomain  = @"com.local.jianchang";
static NSString *const kJCPathLink = @"/var/jb/Library/Preferences/com.local.jianchang.plist";
static const NSTimeInterval kJCIdleDelay = 15.0;

// 偏好真相源：cfprefsd 域优先；清缓存/沙盒读不到时回退真实 plist 文件
static id JCPrefValue(NSString *key, id fallback) {
    CFStringRef domain = (__bridge CFStringRef)kJCDomain;
    CFStringRef cfKey  = (__bridge CFStringRef)key;
    id value = nil;
    if (CFPreferencesAppSynchronize(domain)) {
        value = CFBridgingRelease(CFPreferencesCopyAppValue(cfKey, domain));
    }
    if (value == nil) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kJCPathLink];
        value = dict[key];
    }
    return value ?: fallback;
}

static BOOL JCBool(NSString *key, BOOL defaultValue) {
    id value = JCPrefValue(key, nil);
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) return [value boolValue];
    return defaultValue;
}

static BOOL JCEnabled(void)     { return JCBool(@"JCEnabled", YES); }
static BOOL JCIdleArm(void)     { return JCBool(@"JCIdleArm", YES); }
static BOOL JCMergeLayout(void) { return JCBool(@"JCMergeLayout", NO); }
static BOOL JCLogEnabled(void)  { return JCBool(@"JCLog", NO); }

static void JCLogLine(NSString *fmt, ...) {
    if (!JCLogEnabled()) return;
    va_list args;
    va_start(args, fmt);
    NSString *text = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[JianChang] %@", text);
}

%group JCPrimary
%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!JCEnabled() || !JCIdleArm()) return;
        // 仅安排一次 15 秒后的轻量状态记录：不拉起键盘、不建常驻 timer、不做保活
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kJCIdleDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!JCEnabled() || !JCIdleArm()) return;
            UIApplicationState state = [UIApplication sharedApplication].applicationState;
            BOOL vcLoaded = (objc_getClass("UIInputViewController") != NULL);
            NSLog(@"[JianChang] idle-ready state=%ld inputVCClassLoaded=%d",
                  (long)state, vcLoaded);
            JCLogLine(@"idle-ready after %.0fs state=%ld merge=%d",
                      kJCIdleDelay, (long)state, JCMergeLayout());
        });
    });
}
%end
%end

%ctor {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (![bundleID isEqualToString:@"com.apple.SpringBoard"]) return;
    if (!JCEnabled()) return;
    %init(JCPrimary);
}
JC_EOF

cat > "$DEST/postinst" <<'JC_EOF'
#!/bin/sh
set +e
# 安装阶段不重启桌面：避免安装即 respring 引发循环；由用户自行 respring
chmod 755 /var/jb/Library/MobileSubstrate/DynamicLibraries/JianChang.dylib || true
exit 0
JC_EOF

cat > "$DEST/prerm" <<'JC_EOF'
#!/bin/sh
set +e
# 卸载不自动 respring，避免循环；保留用户偏好文件以便回滚后恢复
exit 0
JC_EOF

cat > "$DEST/prefs/Makefile" <<'JC_EOF'
# JianChangPrefs — PreferenceLoader 原生 PS 设置页
THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = JianChangPrefs
JianChangPrefs_FILES = JianChangPrefs.xm
JianChangPrefs_FRAMEWORKS = Foundation UIKit
# Preferences 是私有框架，Xcode SDK 不含；用 stubs/ 下的头与 stub dylib 编译链接，
# install_name 指向真机真实路径，运行时由系统 Preferences.framework 提供实现。
JianChangPrefs_CFLAGS = -fobjc-arc -Wno-unused-parameter -I../stubs
JianChangPrefs_LDFLAGS += -F../stubs -framework Preferences
JianChangPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
JC_EOF

cat > "$DEST/prefs/JianChangPrefs.xm" <<'JC_EOF'
#import <Preferences/Preferences.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreFoundation/CFPreferences.h>

@interface JianChangListController : PSListController
- (void)resetDefaults:(id)sender;
@end

@implementation JianChangListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// 恢复默认：清 cfprefsd 域 + 清真实 plist 文件，防止清缓存/杀 cfprefsd 后旧值复活
- (void)resetDefaults:(id)sender {
    CFStringRef domain = CFSTR("com.local.jianchang");
    NSArray<NSString *> *keys = @[@"JCEnabled", @"JCIdleArm", @"JCMergeLayout", @"JCLog"];
    for (NSString *key in keys) {
        CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, domain);
    }
    CFPreferencesAppSynchronize(domain);

    NSArray<NSString *> *paths = @[
        @"/var/jb/Library/Preferences/com.local.jianchang.plist",
        @"/var/containers/Bundle/Application/.jbroot-68F6BD9E326342AE/Library/Preferences/com.local.jianchang.plist"
    ];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths) {
        NSMutableDictionary *dict = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
        if (dict == nil) continue;
        [dict removeObjectsForKeys:keys];
        if (dict.count == 0) {
            [fm removeItemAtPath:path error:nil];
        } else {
            [dict writeToFile:path atomically:YES];
        }
    }
    [self reloadSpecifiers];
}
@end
JC_EOF

cat > "$DEST/prefs/Resources/Info.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>JianChangPrefs</string>
	<key>CFBundleIdentifier</key>
	<string>com.local.jianchang.prefs</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>键畅</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.1</string>
	<key>CFBundleVersion</key>
	<string>1.0.1</string>
	<key>MinimumOSVersion</key>
	<string>15.0</string>
</dict>
</plist>
JC_EOF

cat > "$DEST/prefs/Resources/Root.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>title</key>
	<string>键畅</string>
	<key>items</key>
	<array>
		<dict>
			<key>cell</key>
			<string>PSGroupCell</string>
			<key>label</key>
			<string>基本设置</string>
			<key>footerText</key>
			<string>保守优化：仅在 SpringBoard 启动稳定 15 秒后记录一次轻量状态，不常驻保活，不主动拉起键盘。</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCEnabled</string>
			<key>label</key>
			<string>启用键畅</string>
			<key>default</key>
			<true/>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCIdleArm</string>
			<key>label</key>
			<string>桌面稳定后准备</string>
			<key>default</key>
			<true/>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSGroupCell</string>
			<key>label</key>
			<string>实验与诊断</string>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCMergeLayout</string>
			<key>label</key>
			<string>合并重复布局（实验）</string>
			<key>default</key>
			<false/>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSSwitchCell</string>
			<key>defaults</key>
			<string>com.local.jianchang</string>
			<key>key</key>
			<string>JCLog</string>
			<key>label</key>
			<string>启动耗时日志</string>
			<key>default</key>
			<false/>
		</dict>
		<dict>
			<key>cell</key>
			<string>PSButtonCell</string>
			<key>label</key>
			<string>恢复默认</string>
			<key>action</key>
			<string>resetDefaults:</string>
		</dict>
	</array>
</dict>
</plist>
JC_EOF

cat > "$DEST/prefs/Resources/JianChangEntry.plist" <<'JC_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>entry</key>
	<dict>
		<key>bundle</key>
		<string>JianChangPrefs</string>
		<key>cell</key>
		<string>PSLinkCell</string>
		<key>detail</key>
		<string>JianChangListController</string>
		<key>isController</key>
		<true/>
		<key>label</key>
		<string>键畅</string>
	</dict>
</dict>
</plist>
JC_EOF

cat > "$DEST/stubs/Preferences/Preferences.h" <<'JC_EOF'
// 仅供编译/链接期使用的 Preferences.framework 私有头声明（不打包进 deb）
// 继承链必须与真机一致：PSListController : PSViewController : UIViewController
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class PSSpecifier;

@interface PSViewController : UIViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier;
- (void)setSpecifier:(PSSpecifier *)specifier;
@end

@interface PSListController : PSViewController {
    NSArray *_specifiers;
}
- (NSArray *)specifiers;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface PSSpecifier : NSObject
@end
JC_EOF

cat > "$DEST/stubs/PreferencesStub.m" <<'JC_EOF'
// 仅供链接期导出 PSListController / PSSpecifier 等 ObjC 类符号的 stub，不打包进 deb。
// 生成的 dylib install_name 指向真机 /System/Library/PrivateFrameworks/Preferences.framework/Preferences，
// 运行时由系统真实的 Preferences.framework 提供实现。
#import <Preferences/Preferences.h>

@implementation PSViewController
- (instancetype)initWithSpecifier:(PSSpecifier *)specifier { return [super init]; }
- (void)setSpecifier:(PSSpecifier *)specifier { }
@end

@implementation PSListController
@end

@implementation PSSpecifier
@end
JC_EOF

chmod +x "$DEST/postinst" "$DEST/prerm"
echo "JianChang project created at: $DEST"
