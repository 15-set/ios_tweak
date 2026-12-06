export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# Dopamine RootHide（隐根） / iOS 15.3.1 / iphoneos-arm64e
# 使用 roothide/theos，构建时由 workflow 导出 THEOS_PACKAGE_SCHEME=roothide，
# Theos 会把 dylib 依赖改成 @loader_path/.jbroot/... 并生成 .roothidepatch 标记。

INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

# 两个 tweak:
#   AlertClick          -> filter Any=true，注入所有进程，运行时按白名单决定是否工作
#   AlertClickSettings  -> 注入 com.apple.Preferences，提供独立设置面板
TWEAK_NAME = AlertClick AlertClickSettings

AlertClick_FILES = Tweak.xm
AlertClick_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
AlertClick_FRAMEWORKS = UIKit Foundation
AlertClick_LDFLAGS += -Wl,-undefined,dynamic_lookup

AlertClickSettings_FILES = Settings.xm
AlertClickSettings_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
AlertClickSettings_FRAMEWORKS = UIKit Foundation
# 必须真正链接 Preferences.framework（用仓库自带 tbd stub），否则 iOS 15 上
# PSListController/PSSpecifier 符号无法解析，dylib 加载失败。
AlertClickSettings_LDFLAGS += -F$(THEOS_PROJECT_DIR)/stubs -framework Preferences

include $(THEOS_MAKE_PATH)/tweak.mk
