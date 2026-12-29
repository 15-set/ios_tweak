# JianChang / 键畅 — Theos roothide Makefile
# 目标：iPhone 13 Pro Max / iOS 15.3.1 / Dopamine 2.4.9.25 / RootHide / ElleKit
# 双架构 arm64 + arm64e（roothide），最低目标 iOS 15.0，不依赖任何第三方引擎

THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = JianChang
JianChang_FILES = Tweak.xm
JianChang_FRAMEWORKS = Foundation UIKit CoreFoundation QuartzCore
JianChang_CFLAGS = -fobjc-arc -Wno-unused-parameter

include $(THEOS_MAKE_PATH)/tweak.mk

# PreferenceLoader 入口 plist 必须随包安装，否则设置页不显示
after-stage::
	install -d $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences
	cp -f prefs/Resources/JianChangEntry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/JianChang.plist

# 主 tweak + prefs 子工程
SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
