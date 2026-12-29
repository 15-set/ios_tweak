键畅 / JianChang 1.0.0 — Theos rootless 工程使用说明
环境：iPhone 13 Pro Max / iOS 15.3.1 / Dopamine 2.4.9.25 / RootHide / ElleKit / arm64

【目录树】
work/jianchang/
├── Makefile                          主 Makefile（rootless / arm64 / iOS 15.0 / 含 prefs 子工程）
├── control                           com.local.jianchang 1.0.0 iphoneos-arm64
├── JianChang.plist                   注入过滤：仅 Bundles = com.apple.SpringBoard
├── Tweak.xm                          主逻辑（Objective-C + Logos）
├── postinst / prerm                  维护脚本（不自动 respring）
├── create_project.sh                 一键重建全部工程文件
├── build.sh                          一键编译 deb
├── verify.sh                         本机静态实证自检
├── README.txt                        本文件
├── SELFCHECK.txt                     编译风险、注入范围与七项自检
└── prefs/
    ├── Makefile                      PreferenceLoader bundle 子工程
    ├── JianChangPrefs.xm             原生 PSListController + 恢复默认
    └── Resources/
        ├── Info.plist                JianChangPrefs.bundle 元信息
        ├── Root.plist                设置页：启用键畅 / 桌面稳定后准备 / 合并重复布局（实验，默认关）/ 启动耗时日志（默认关）/ 恢复默认
        └── JianChangEntry.plist      PreferenceLoader 入口（Makefile 安装为 Library/PreferenceLoader/Preferences/JianChang.plist）

【一键重建工程】
bash create_project.sh [目标目录]     不传参则写到脚本所在目录

【编译】
export THEOS=/opt/theos              改成你本机 Theos 路径
bash build.sh
或：make clean package

【生成 Deb 路径】
work/jianchang/packages/com.local.jianchang_1.0.0_iphoneos-arm64.deb

【安装 + respring】
把 deb 传到手机 /var/mobile/Documents/，用 Sileo 或 Filza 安装；或 SSH：
dpkg -i /var/mobile/Documents/com.local.jianchang_1.0.0_iphoneos-arm64.deb
killall -9 SpringBoard

偏好文件真实路径（RootHide 隐根）：
/var/containers/Bundle/Application/.jbroot-68F6BD9E326342AE/Library/Preferences/com.local.jianchang.plist
（/var/jb/Library/Preferences/com.local.jianchang.plist 为兼容软链，等价）
设置 → 键畅（PreferenceLoader 原生 PS 风格）

【查看日志】
默认日志关闭时，SpringBoard 启动 15 秒后仅输出一条轻量状态：
grep -i '\[JianChang\]' /var/log/syslog
或实时：log stream --predicate 'eventMessage CONTAINS "[JianChang]"'
打开「启动耗时日志」后，才会输出 UIInputViewController 生命周期耗时和合并布局跳过计数。
注意：当前 filter 只注入 SpringBoard，%ctor 只 %init(JCPrimary)；UIInputViewController 分组
代码保留但不注册，因此真机上不会输出其生命周期日志。

【卸载 / 回滚】
dpkg -r com.local.jianchang && killall -9 SpringBoard
彻底清除（连偏好一起删）：
dpkg --purge com.local.jianchang && killall -9 SpringBoard
手动清偏好（设置页「恢复默认」亦可）：
rm -f /var/containers/Bundle/Application/.jbroot-68F6BD9E326342AE/Library/Preferences/com.local.jianchang.plist
killall -9 cfprefsd SpringBoard

【第二阶段（可选，需真机确认后再做）】
确认具体第三方键盘扩展 Bundle ID 后，才把 JianChang.plist 的 Bundles 数组追加该 Bundle ID，
并另建独立过滤 plist；禁止编造 Bundle ID、禁止 Classes: UIApplication 全量注入。
