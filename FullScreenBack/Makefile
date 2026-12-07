export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 自包含注入版：install name = @rpath/FullScreenBack.dylib
# 不使用 roothide scheme，不依赖 libsubstrate/ellekit，注入任意 IPA

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FullScreenBack

FullScreenBack_FILES = Tweak.xm
FullScreenBack_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-deprecated-declarations
FullScreenBack_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
