export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0
export THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AutoVPNDiag

AutoVPNDiag_FILES = Tweak.xm
AutoVPNDiag_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-objc-method-access
AutoVPNDiag_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
