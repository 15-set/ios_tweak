export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# roothide 包 = 默认安装前缀（/Library/...，真实根）+ 架构 iphoneos-arm64e。
# 当前 Theos 主线已移除 roothide scheme，所以这里不设 THEOS_PACKAGE_SCHEME，
# 走默认（rootful 布局）；架构由 control 的 Architecture: iphoneos-arm64e 指定，
# 双切片由 ARCHS = arm64 arm64e 产出。与原包布局完全一致。

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BatteryCycleTime

BatteryCycleTime_FILES = Tweak.xm
BatteryCycleTime_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleTime_FRAMEWORKS = UIKit Foundation
BatteryCycleTime_PRIVATE_FRAMEWORKS =

include $(THEOS_MAKE_PATH)/tweak.mk

# 面板与 PreferenceLoader 入口随 layout/ 自动进包（由 build.sh 还原面板二进制）
