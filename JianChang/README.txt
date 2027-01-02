键畅 1.0.38 · D0139 / RootHide 实验版（arm64 + arm64e，iOS 15+，零第三方依赖）

【当前分支】jianchang-doubao-wechat-stable-141
在 D0138「注销后桌面唤醒 + 隔离微信模块」基础上，新增独立的豆包隔离模块（com.bot.doubao），
并把微信首次触摸让出时序稳定下来；抖音极速版模块（com.ss.iphone.ugc.aweme.lite）保持不变。

【组成】
- JianChang.dylib          主 tweak，仅注入 SpringBoard / Minis / Notes
- JianChangDesktopWake.dylib  注销后桌面唤醒（设置页「注销后桌面唤醒」总开关，默认开）
- JianChangWeChat.dylib    微信隔离模块：启动静默预热键盘，首次触摸/底部区域立即停止并还原
- JianChangDouyin.dylib    抖音极速版隔离模块（逻辑同微信，独立进程、独立 bundle）
- JianChangDoubao.dylib    豆包隔离模块：激活后 3 秒内每 100ms 重试，直到豆包主窗口就绪再预热；
                           预热开始后 4 秒内以触摸位置（上方=提前让出，底部 88pt=立即停止）保护操作
- JianChangPrefs           设置面板（键畅）

【使用与边界】
启用「注销后桌面唤醒」并注销，解锁停在桌面；首次打开微信/豆包/抖音极速版时，各自进程内的隔离模块
会尝试用系统远程键盘窗口做一次静默预热并立即还原。只尝试当前键盘一次，不保证第三方输入法可用，
请勿在临时输入框里输入内容。设置页「查看上次结果」可看桌面唤醒上次记录。

【构建】GitHub Actions: Build JianChang roothide（push 本分支自动触发），产物 12 个文件（6 个组件 × arm64/arm64e）
【deb 打包】CI 的 package job（macos-15）下载 12 个分架构产物，ldid -S 逐片签名后合并为 fat（arm64+arm64e），
  按 RootHide 布局（Library/...，所有父目录 DIRTYPE，无根目录条目）打包为
  com.local.jianchang_1.0.38-1_iphoneos-arm64e.deb，artifact 名 jianchang-deb-roothide。
  本地复现：python3 pack_deb.py <12文件目录> out.deb --ldid <ldid路径>；python3 verify_deb.py out.deb
【自检】bash verify.sh（源码静态实证）；bash verify.sh <artifact解包目录> 追加 Mach-O 实证；python3 verify_deb.py <deb>（deb 结构/签名实证）
