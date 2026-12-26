export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

# 只注入 SpringBoard，做文件夹背景圆角动画连续跟随（完全自包含）
TWEAK_NAME = SBFolderRound
SBFolderRound_FILES = Tweak.xm
SBFolderRound_FRAMEWORKS = UIKit QuartzCore CoreFoundation
SBFolderRound_CFLAGS = -fobjc-arc -fblocks

include $(THEOS_MAKE_PATH)/tweak.mk
