export ARCHS = arm64e
export TARGET = iphone:clang:latest:15.0

# 补丁只注入 SpringBoard：在跳转发起侧拦截 prefs: URL，
# 跳转前关闭 Preferences，延时后冷启动目标页，规避与 SettingsRevamp 的导航栈冲突。
TWEAK_NAME = QPSRCompat
QPSRCompat_FILES = Tweak.x
QPSRCompat_FRAMEWORKS = Foundation UIKit
QPSRCompat_CFLAGS = -Wall -Wno-unused-function

# SpringBoard 注入，安装后自动重启 SpringBoard 使 hook 生效
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
