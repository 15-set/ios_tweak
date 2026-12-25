TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = MemKeeper
MemKeeper_FILES = Tweak.m
MemKeeper_CFLAGS = -fobjc-arc -Wall -Wextra
MemKeeper_FRAMEWORKS = Foundation CoreFoundation UIKit
MemKeeper_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += daemon prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
