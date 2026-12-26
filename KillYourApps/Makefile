TARGET := iphone:clang:latest:14.0
ARCHS = arm64e
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KillYourApps KYATrim
KYATrim_ARCHS = arm64 arm64e
KYATrim_FILES = KYATrim.m
KYATrim_CFLAGS = -fobjc-arc -Wall
KYATrim_FRAMEWORKS = UIKit Foundation
KillYourApps_FILES = Tweak.xm
KillYourApps_CFLAGS = -fobjc-arc -Wall -Wextra -I$(THEOS)/vendor/include
KillYourApps_LDFLAGS = -Wl,-fixup_chains
KillYourApps_FRAMEWORKS = Foundation IOKit

BUNDLE_NAME = KingKillYourAppsPref
KingKillYourAppsPref_FILES = Preferences/KYAListController.m
KingKillYourAppsPref_INSTALL_PATH = /Library/PreferenceBundles
KingKillYourAppsPref_PLIST = Preferences/Info.plist
KingKillYourAppsPref_FRAMEWORKS = UIKit
KingKillYourAppsPref_LDFLAGS = -Wl,-fixup_chains -Wl,-undefined,dynamic_lookup
KingKillYourAppsPref_CFLAGS = -fobjc-arc -Wall -I$(THEOS)/vendor/include
KingKillYourAppsPref_RESOURCE_DIRS = Resources/icons

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

after-stage::
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/DEBIAN"$(ECHO_END)
	$(ECHO_NOTHING)cp layout/DEBIAN/postinst "$(THEOS_STAGING_DIR)/DEBIAN/postinst"$(ECHO_END)
	$(ECHO_NOTHING)chmod 755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst"$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/KingKillYourAppsPref.bundle"$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/icons/icon.png Resources/icons/icon@2x.png Resources/icons/icon@3x.png "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/KingKillYourAppsPref.bundle/"$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences"$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/KingKillYourApps.plist "$(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/KingKillYourApps.plist"$(ECHO_END)

after-install::
	install.exec "sbreload"
