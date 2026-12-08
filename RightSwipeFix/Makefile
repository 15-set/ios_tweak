export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BXEdgeSwipeBack

BXEdgeSwipeBack_FILES = Tweak.xm SettingsHook.xm
BXEdgeSwipeBack_CFLAGS = -fobjc-arc -Wall -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
BXEdgeSwipeBack_FRAMEWORKS = UIKit Foundation WebKit
# SettingsHook uses PSSpecifier from Preferences.framework; resolve that ObjC
# class at runtime instead of linking a tbd stub (CI's SDK has no tbd).
BXEdgeSwipeBack_LDFLAGS += -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
