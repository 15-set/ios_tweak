TARGET = iphone:clang:latest:15.0
AutoVPNControlPrefs_ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AutoVPNControlPrefs
AutoVPNControlPrefs_FILES = AVCListController.m AVAppListController.m AVExtrasController.m
AutoVPNControlPrefs_CFLAGS = -fobjc-arc -Wall -Wextra
AutoVPNControlPrefs_FRAMEWORKS = UIKit
AutoVPNControlPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
AutoVPNControlPrefs_INSTALL_PATH = /Library/PreferenceBundles
AutoVPNControlPrefs_RESOURCE_DIRS = Resources

include $(THEOS_MAKE_PATH)/bundle.mk
