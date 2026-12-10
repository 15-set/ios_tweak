export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = HZUIEnhance

HZUIEnhance_FILES = Tweak.xm
HZUIEnhance_CFLAGS = -fobjc-arc -Wall -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
HZUIEnhance_FRAMEWORKS = UIKit Foundation
# PSSpecifier is resolved at runtime via objc_getClass; no Preferences tbd in CI SDK.
HZUIEnhance_LDFLAGS += -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
