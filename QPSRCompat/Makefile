export ARCHS = arm64e
export TARGET = iphone:clang:latest:15.0

# 补丁只注入 SpringBoard：在跳转发起侧拦截 prefs: URL，
# 跳转前弹确认框，用户确认后关闭 Preferences 再冷启动目标页，
# 规避与 SettingsRevamp 的导航栈冲突。
TWEAK_NAME = QPSRCompat
QPSRCompat_FILES = Tweak.x
QPSRCompat_FRAMEWORKS = Foundation UIKit
QPSRCompat_CFLAGS = -fobjc-arc -Wall -Wno-unused-function

# 不设 INSTALL_TARGET_PROCESSES：避免 Theos 在安装后自动重启 SpringBoard。
# 是否注销由用户决定，deb 的 postinst 也去掉强制 killall。

include $(THEOS)/makefiles/common.mk

# 偏好面板作为子工程一起编译成真实 bundle dylib（入口能被识别的前提）
SUBPROJECTS += QPSRCompatPrefs

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/aggregate.mk
