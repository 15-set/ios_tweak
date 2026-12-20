TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VPNInterfaceProbe
VPNInterfaceProbe_FILES = Tweak.m
VPNInterfaceProbe_CFLAGS = -fobjc-arc -Wall -Wextra
VPNInterfaceProbe_FRAMEWORKS = Foundation
VPNInterfaceProbe_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk
