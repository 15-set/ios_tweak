TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AutoVPNControlPrefs
AutoVPNControlPrefs_FILES = AVCListController.m
AutoVPNControlPrefs_FRAMEWORKS = UIKit
AutoVPNControlPrefs_PRIVATE_FRAMEWORKS = Preferences
AutoVPNControlPrefs_INSTALL_PATH = /Library/PreferenceBundles
AutoVPNControlPrefs_RESOURCE_DIRS = Resources

include $(THEOS_MAKE_PATH)/bundle.mk
