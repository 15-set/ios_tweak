export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 本包按 roothide arm64e 打包（iOS 15.3.1 / ElleKit roothide）。
# 别的环境把下面这行换成 rootless，或整行删掉走 rootful。
export THEOS_PACKAGE_SCHEME = roothide

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BatteryCycleTime

BatteryCycleTime_FILES = Tweak.xm
BatteryCycleTime_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
BatteryCycleTime_FRAMEWORKS = UIKit Foundation
BatteryCycleTime_PRIVATE_FRAMEWORKS =

include $(THEOS_MAKE_PATH)/tweak.mk

# PreferenceLoader 入口随包；面板二进制从原 deb 里抽（见 build.sh）
internal-all::
	@mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"
	@cp -f layout/Library/PreferenceLoader/Preferences/BatteryCycleTimeSettings.plist \
		"$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/" 2>/dev/null || true

after-install::
	install.exec "killall -HUP SpringBoard 2>/dev/null || sbreload"
