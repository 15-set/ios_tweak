export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# Dopamine RootHide（隐根） / iOS 15.3.1 / iphoneos-arm64e
# THEOS_PACKAGE_SCHEME=roothide 由 workflow 导出。

INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

# 1) 主 tweak：filter Any，运行时按白名单决定是否 hook
TWEAK_NAME = AlertClick

AlertClick_FILES = Tweak.xm
AlertClick_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
AlertClick_FRAMEWORKS = UIKit Foundation
AlertClick_LDFLAGS += -Wl,-undefined,dynamic_lookup

# 2) 设置面板：编译成真正的 PreferenceBundle（可执行文件 + Info.plist），
#    而不是靠 tweak 注入类。PreferenceLoader 必须有 bundle 可执行文件
#    才能加载 detail 类，否则设置里报 "There appears to be an error with these preferences!"。
BUNDLE_NAME = AlertClickSettings
AlertClickSettings_FILES = Settings.xm
AlertClickSettings_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
AlertClickSettings_FRAMEWORKS = UIKit Foundation
# 用仓库 tbd stub 提供 Preferences 类符号（install_name 指向真实系统路径）
AlertClickSettings_LDFLAGS += -F$(THEOS_PROJECT_DIR)/stubs -framework Preferences
AlertClickSettings_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk
