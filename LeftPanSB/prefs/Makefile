# LeftPanSBPrefs - preference bundle
# macOS/Xcode SDK has Preferences headers but no Preferences.tbd, so do NOT
# link it. PSListController classes resolve at dlopen time via dynamic_lookup.
ifeq ($(filter rootless roothide,$(THEOS_PACKAGE_SCHEME)),)
TARGET := iphone:clang:latest:12.2
LeftPanSBPrefs_ARCHS = arm64
else
TARGET := iphone:clang:latest:15.0
LeftPanSBPrefs_ARCHS = arm64 arm64e
endif

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = LeftPanSBPrefs

LeftPanSBPrefs_FILES = LeftPanSBRootListController.m
LeftPanSBPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
LeftPanSBPrefs_FRAMEWORKS = UIKit Foundation
LeftPanSBPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
LeftPanSBPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
