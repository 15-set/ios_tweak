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

# v2.8.6：不再编译偏好面板 bundle —— 设置页里不再有本插件入口。
# iOS 15 + SettingsRevamp 下自定义 PSListController 面板在退出/销毁路径会崩，
# 且纯只读也无解；跳转兼容逻辑全在 Tweak 侧，无需面板。
# QPSRCompat.plist 仍注入 Preferences（PSURLManager processURL 跳转 hook 必须保留）。

include $(THEOS_MAKE_PATH)/tweak.mk
