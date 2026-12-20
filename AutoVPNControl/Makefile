TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AutoVPNControl
AutoVPNControl_FILES = Tweak.m
AutoVPNControl_CFLAGS = -fobjc-arc -Wall -Wextra
AutoVPNControl_FRAMEWORKS = Foundation UIKit
AutoVPNControl_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
