export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

# 主补充 tweak：只注入 SpringBoard，做文件夹背景圆角动画跟随
TWEAK_NAME = DesktopCustom
DesktopCustom_FILES = Tweak.xm
DesktopCustom_FRAMEWORKS = UIKit QuartzCore
DesktopCustom_CFLAGS = -fobjc-arc

# 设置面板 bundle
BUNDLE_NAME = DesktopCustomPrefs
DesktopCustomPrefs_FILES = DesktopCustomPrefs.xm
DesktopCustomPrefs_FRAMEWORKS = UIKit
DesktopCustomPrefs_CFLAGS = -fobjc-arc
DesktopCustomPrefs_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

after-install::
	install.exec "killall -9 Preferences 2>/dev/null; true"
