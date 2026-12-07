export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

# 隐根多巴胺 (Dopamine roothide) / iOS 15.3.1
# 交付 dylib（注入到 QQ），不依赖 substrate 运行期的类符号查找。

INSTALL_TARGET_PROCESSES = QQ

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QQAntiRecall

QQAntiRecall_FILES = Tweak.xm
QQAntiRecall_CFLAGS = -fobjc-arc -Wall -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-deprecated-declarations
QQAntiRecall_FRAMEWORKS = UIKit Foundation
# 允许运行时动态解析 objc 类（%hook 类在运行时才存在时也安全）
QQAntiRecall_LDFLAGS += -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
