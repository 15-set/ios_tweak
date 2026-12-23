TARGET := iphone:clang:latest:14.0
ARCHS = arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KillYourApps
KillYourApps_FILES = Tweak.xm
KillYourApps_CFLAGS = -fobjc-arc -Wall -Wextra -I$(THEOS)/vendor/include
KillYourApps_LDFLAGS = -Wl,-fixup_chains
KillYourApps_FRAMEWORKS = Foundation

BUNDLE_NAME = KillYourAppsPref
KillYourAppsPref_FILES = Preferences/KYAListController.m
KillYourAppsPref_INSTALL_PATH = /Library/PreferenceBundles
KillYourAppsPref_PLIST = Preferences/Info.plist
KillYourAppsPref_FRAMEWORKS = UIKit
KillYourAppsPref_PRIVATE_FRAMEWORKS = Preferences
KillYourAppsPref_LDFLAGS = -Wl,-fixup_chains -Wl,-undefined,dynamic_lookup -F$(SYSROOT)/System/Library/PrivateFrameworks
KillYourAppsPref_CFLAGS = -fobjc-arc -Wall -I$(THEOS)/vendor/include

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

after-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/KillYourAppsPref.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/KillYourAppsPref.plist"$(ECHO_END)

after-install::
	install.exec "sbreload"
