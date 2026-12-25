TARGET = iphone:clang:latest:15.0
MemKeeperPrefs_ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MemKeeperPrefs
MemKeeperPrefs_FILES = MKListController.m MKAppListController.m MKLogController.m
MemKeeperPrefs_CFLAGS = -fobjc-arc -Wall -Wextra
MemKeeperPrefs_FRAMEWORKS = UIKit
MemKeeperPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
MemKeeperPrefs_INSTALL_PATH = /Library/PreferenceBundles
MemKeeperPrefs_RESOURCE_DIRS = Resources

include $(THEOS_MAKE_PATH)/bundle.mk
