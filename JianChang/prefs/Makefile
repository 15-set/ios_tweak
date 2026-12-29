# JianChangPrefs — PreferenceLoader 原生 PS 设置页
THEOS_PACKAGE_SCHEME = roothide
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = JianChangPrefs
JianChangPrefs_FILES = JianChangPrefs.xm
JianChangPrefs_FRAMEWORKS = Foundation UIKit
# Preferences 是私有框架，Xcode SDK 不含；用 stubs/ 下的头与 stub dylib 编译链接，
# install_name 指向真机真实路径，运行时由系统 Preferences.framework 提供实现。
JianChangPrefs_CFLAGS = -fobjc-arc -Wno-unused-parameter -I../stubs
JianChangPrefs_LDFLAGS += -F../stubs -framework Preferences
JianChangPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
