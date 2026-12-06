export ARCHS = arm64e
export TARGET = iphone:clang:latest:15.0

TWEAK_NAME = DismissAlertInject
DismissAlertInject_FILES = Tweak.x
DismissAlertInject_FRAMEWORKS = Foundation UIKit
DismissAlertInject_CFLAGS = -fobjc-arc -Wall -Wno-unused-function

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
