export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# roothide 包 = 默认安装前缀（/Library/...，真实根）+ 架构 iphoneos-arm64e。
# 当前 Theos 主线已移除 roothide scheme，所以这里不设 THEOS_PACKAGE_SCHEME，
# 走默认（rootful 布局）；架构由 control 的 Architecture: iphoneos-arm64e 指定，
# 双切片由 ARCHS = arm64 arm64e 产出。与原包布局完全一致。

INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

# 两个 tweak：
#   BatteryCycleTime    -> 注入 SpringBoard，负责计时/统计/自愈（原逻辑，未改动）
#   BatteryCycleSettings -> 注入 com.apple.Preferences，负责把「电池周期」内嵌到电池页
TWEAK_NAME = BatteryCycleTime BatteryCycleSettings

BatteryCycleTime_FILES = Tweak.xm
BatteryCycleTime_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleTime_FRAMEWORKS = UIKit Foundation
BatteryCycleTime_PRIVATE_FRAMEWORKS =

BatteryCycleSettings_FILES = SettingsHook.xm
BatteryCycleSettings_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleSettings_FRAMEWORKS = UIKit Foundation
# 不要 -framework Preferences：
# Xcode 的 iOS SDK 不含 System/Library/PrivateFrameworks（只有公共框架），
# -F 指向它必然 "search path not found / framework not found"。
# 头文件由 Theos 提供；PSListController/PSSpecifier 的类符号留给运行时解析——
# 注入目标 com.apple.Preferences 本身已加载 Preferences.framework，
# dyld 会在运行时把这些 ObjC 类符号绑定到目标进程里的实现。
BatteryCycleSettings_LDFLAGS += -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

# 面板与 PreferenceLoader 入口随 layout/ 自动进包（由 build.sh 还原面板二进制）
