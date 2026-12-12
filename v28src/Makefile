export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BXEdgeSwipeBack

BXEdgeSwipeBack_FILES = Tweak.xm BXAppListHook.xm BXBlacklistPrefs.m
BXEdgeSwipeBack_CFLAGS = -fobjc-arc -Wall -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
BXEdgeSwipeBack_FRAMEWORKS = UIKit Foundation
# v62: WebKit is intentionally NOT linked (resolved at runtime via objc_getClass)
# so the dylib has no hard WebKit dependency that could block loading inside
# restricted system apps such as Files.
# BXAppListHook uses PSSpecifier from Preferences.framework; resolve it at
# runtime (CI SDK has no Preferences tbd).
BXEdgeSwipeBack_LDFLAGS += -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
