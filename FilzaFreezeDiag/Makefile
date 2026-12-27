TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FilzaFreezeDiag
FilzaFreezeDiag_FILES = Tweak.xm
FilzaFreezeDiag_CFLAGS = -fobjc-arc -Wall -Wextra
FilzaFreezeDiag_FRAMEWORKS = Foundation UIKit CoreFoundation
FilzaFreezeDiag_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk
