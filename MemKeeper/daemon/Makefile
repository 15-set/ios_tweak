TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TOOL_NAME = memkeeperd
memkeeperd_FILES = memkeeperd.m
memkeeperd_CFLAGS = -fobjc-arc -Wall -Wextra
memkeeperd_FRAMEWORKS = Foundation CoreFoundation
memkeeperd_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
