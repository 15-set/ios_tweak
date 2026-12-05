export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 自包含插件「手机亮屏」v29：
#   - SpringBoard：内置计时引擎后台写 state.plist
#   - Preferences：在电池页插入入口，点开只读显示亮屏/熄屏/合计三行
# 不再依赖「电池周期」主插件，不携带面板/PreferenceLoader 入口。
# 架构 arm64/arm64e，control 声明 iphoneos-arm64e，roothide 原生 .jbroot 布局。

# 安装后重载设置让入口立即出现；SpringBoard 侧引擎需用户 respring 一次启动
INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

# 单 dylib 注入两个进程（filter 由 workflow 生成，含 Preferences + springboard）
TWEAK_NAME = BatteryCycleEmbeddedSettings

BatteryCycleEmbeddedSettings_FILES = SettingsHook.xm
BatteryCycleEmbeddedSettings_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleEmbeddedSettings_FRAMEWORKS = UIKit Foundation
# 用真实 stub dylib 提供 Preferences 私有类符号（dynamic_lookup 会导致加载失败）。
# -weak_framework：SpringBoard 不加载 Preferences.framework 时也能安全加载本 dylib，
#   计时引擎与设置页 hook 靠 %ctor 里的 bundle 分流，不依赖该类符号解析。
BatteryCycleEmbeddedSettings_LDFLAGS += -F$(THEOS_PROJECT_DIR)/stubs -weak_framework Preferences

include $(THEOS_MAKE_PATH)/tweak.mk
