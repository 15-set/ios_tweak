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
BatteryCycleSettings_PRIVATE_FRAMEWORKS = Preferences
# CI 用 Xcode SDK（非 $THEOS/sdks），Theos 不会自动加 Xcode 的私有框架搜索路径；
# 显式指向 Xcode SDK 的 PrivateFrameworks，否则 ld 报 "framework 'Preferences' not found"。
PREF_FW_DIR := $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)/System/Library/PrivateFrameworks
BatteryCycleSettings_LDFLAGS += -F$(PREF_FW_DIR)

include $(THEOS_MAKE_PATH)/tweak.mk

# 面板与 PreferenceLoader 入口随 layout/ 自动进包（由 build.sh 还原面板二进制）
