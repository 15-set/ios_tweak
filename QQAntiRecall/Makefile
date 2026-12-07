export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 自包含注入版：install name = @rpath/QQAntiRecall.dylib
# 不使用 roothide scheme，不依赖 libsubstrate，直接注入 QQ.ipa

INSTALL_TARGET_PROCESSES = QQ

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QQAntiRecall

QQAntiRecall_FILES = Tweak.xm
QQAntiRecall_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-deprecated-declarations
QQAntiRecall_FRAMEWORKS = UIKit Foundation
# 自包含实现：objc_getClass/sel_registerName 由 libobjc 提供（系统库），无需 substrate

include $(THEOS_MAKE_PATH)/tweak.mk
