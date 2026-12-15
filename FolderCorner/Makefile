export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FolderCornerPrefs
FolderCornerPrefs_FILES = FolderCornerPrefs.xm
FolderCornerPrefs_FRAMEWORKS = UIKit
FolderCornerPrefs_PRIVATE_FRAMEWORKS = Preferences
FolderCornerPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
