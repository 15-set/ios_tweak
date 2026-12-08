export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BXEdgeSwipeBack BXSettingsHook

BXEdgeSwipeBack_FILES = Tweak.xm
BXEdgeSwipeBack_CFLAGS = -fobjc-arc -Wall -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
BXEdgeSwipeBack_FRAMEWORKS = UIKit Foundation WebKit

# v20: settings panel hook, injected only into Preferences.
BXSettingsHook_FILES = SettingsHook.xm
BXSettingsHook_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-deprecated-declarations
BXSettingsHook_FRAMEWORKS = UIKit Foundation
# iOS SDK has no public Preferences.framework; resolve ObjC class symbols at
# runtime (Preferences is already loaded in the Settings process).
BXSettingsHook_LDFLAGS += -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
