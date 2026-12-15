export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# RootHide 包：默认根布局(/Library/...)，架构由 control 指定 iphoneos-arm64e，
# 双切片由 ARCHS 产出。不设 THEOS_PACKAGE_SCHEME（当前 Theos 主线已移除 roothide scheme）。

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FolderCorner

FolderCorner_FILES = Tweak.xm
FolderCorner_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable
FolderCorner_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
