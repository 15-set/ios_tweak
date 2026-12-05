# 偏好面板 Bundle（PreferenceLoader）
# 编译真实 dylib 作为 bundle 可执行文件，NSPrincipalClass = QPSRCompatListController。
# 这是入口能被系统识别、面板能点开的前提（纯 plist bundle 在 iOS 15 会报
# 「未能找到其可执行文件的位置」并不显示入口）。
# 路径由 scheme 自动加前缀：roothide -> /var/jb 由 roothide-patcher 处理。

BUNDLE_NAME = QPSRCompatPrefs

QPSRCompatPrefs_FILES = QPSRCompatListController.m
QPSRCompatPrefs_INFOPLIST_FILE = Resources/Info.plist
QPSRCompatPrefs_FRAMEWORKS = UIKit Foundation

# 只用到 Preferences 的 ObjC 类（PSListController/PSSpecifier），没有 C 函数符号，
# 用 dynamic_lookup，运行时由已加载的 Preferences 进程解析。
QPSRCompatPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

QPSRCompatPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/bundle.mk
