# LeftPanSB - global right-edge left-swipe back, SpringBoard-only injection.
# iOS 15.0+ (designed and verified against 15.3.1 headers), rootless + ElleKit.
# Only SpringBoard loads this dylib. See layout/.../LeftPanSB.plist.
# If your toolchain has no arm64e support, drop it and use: ARCHS = arm64

ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LeftPanSB

LeftPanSB_FILES = Tweak.x LPSettings.m LPGestureController.m LPBackAction.m LPHIDEvent.m
LeftPanSB_CFLAGS = -fobjc-arc -Wno-unused-variable -Wno-deprecated-declarations
LeftPanSB_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
