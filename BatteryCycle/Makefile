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
# 关键修复：必须真正链接 Preferences.framework，不能用 -undefined dynamic_lookup。
# 原因：iOS 15 上 PSListController/PSSpecifier 的 ObjC 类符号不会作为独立 dyld 符号导出，
# 若用 dynamic_lookup，dylib 加载进 Preferences 时符号解析失败 → dylib 根本加载不了 →
# %ctor 都不执行、零日志、零入口。HotspotPro 能工作就是因为它的 LC_LOAD_DYLIB 里有
# /System/Library/PrivateFrameworks/Preferences.framework/Preferences（ordinal 5）。
# Xcode SDK 不含私有框架，所以用仓库自带的 tbd stub 提供链接符号；
# 生成的 LC_LOAD_DYLIB 会指向真实系统路径，运行时由已加载 Preferences 的进程满足。
BatteryCycleSettings_LDFLAGS += -F$(THEOS_PROJECT_DIR)/stubs -framework Preferences -Wl,-undefined,error

include $(THEOS_MAKE_PATH)/tweak.mk

# 面板与 PreferenceLoader 入口随 layout/ 自动进包（由 build.sh 还原面板二进制）
