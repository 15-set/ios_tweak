export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = FolderCornerPrefs
FolderCornerPrefs_FILES = FolderCornerPrefs.xm
FolderCornerPrefs_FRAMEWORKS = UIKit
# Theos SDK 不带 Preferences.framework：不链接它，符号在设置进程运行时解析。
FolderCornerPrefs_CFLAGS = -fobjc-arc
FolderCornerPrefs_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
