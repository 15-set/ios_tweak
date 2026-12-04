export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 独立插件「手机亮屏」：只注入 com.apple.Preferences，在电池页插入入口。
# 不包含计时逻辑、不包含 PreferenceLoader 面板、不碰原版「电池周期」任何文件。
# 架构 arm64/arm64e，control 声明 iphoneos-arm64e，roothide 原生 .jbroot 布局。

INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

# 只编译一个 tweak：BatteryCycleEmbeddedSettings -> 注入 com.apple.Preferences
# 文件名必须与原版「电池周期」的 BatteryCycleSettings.dylib 不同，避免 dpkg 文件占用冲突。
TWEAK_NAME = BatteryCycleEmbeddedSettings

BatteryCycleEmbeddedSettings_FILES = SettingsHook.xm
BatteryCycleEmbeddedSettings_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleEmbeddedSettings_FRAMEWORKS = UIKit Foundation
# 必须真正链接 Preferences.framework（iOS 15 私有类符号不独立导出，
# dynamic_lookup 会导致 dylib 加载失败、零日志）。用真实 stub dylib 提供链接符号，
# 生成的 LC_LOAD_DYLIB 指向系统真实路径，由已加载 Preferences 的进程满足。
BatteryCycleEmbeddedSettings_LDFLAGS += -F$(THEOS_PROJECT_DIR)/stubs -framework Preferences

include $(THEOS_MAKE_PATH)/tweak.mk
