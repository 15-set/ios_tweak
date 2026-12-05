# QPSR 跳转兼容（QuickPrefs × SettingsRevamp）

适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide（隐根）/ ElleKit / arm64e / rootless 打包。

## 问题

两个插件同时 hook「设置」的导航/路由：

- **QuickPrefs**（注入 SpringBoard + Preferences）：3D Touch 快捷菜单激活后，用私有 URL
  `prefs:root=%@&path=%@` 经 `-[UIApplication _openURL:]` 打开目标二级页。
- **SettingsRevamp**（只注入 Preferences）：hook `PSURLManager -processURL:animated:fromSearch:withCompletion:`
  及 `PSListController` / `PSUIPrefsListController`，对 specifiers 收纳分组。

设置 App 后台驻留时，Revamp 已重组导航栈与 specifier 索引；QuickPrefs 的 `path=` 定位失效，
于是跳转常卡在设置一级页。

## 方案取舍

### 方案 A（本补丁采用，稳妥）

不修改任何设置内部导航控制器 / push 逻辑。**同时注入 SpringBoard 与 Preferences 两个进程**，
拦截 QuickPrefs 发出的 `prefs:` 私有 URL：

- **Preferences 进程**（设置 App 内点击/长按发起的跳转）：拦到 URL 后写入 pending 文件并发 Darwin
  通知转交 SpringBoard，自身不杀进程、不改导航，拦截本次跳转等待用户确认。若 SpringBoard 2.5 秒内
  未处理，超时兜底直接放行，绝不让跳转丢失。
- **SpringBoard 进程**（桌面 3D Touch 发起的跳转，以及接收 Preferences 的转发）：弹出确认框
  （标题「QPSR 跳转兼容」），由用户决定是否注销「设置」：
  1. 点「注销并跳转」：关闭 Preferences（按 PID `SIGKILL`，失败回退 `killall`）→ 短暂延时 0.45s
     → 用保存的原始 `-[UIApplication _openURL:]` IMP 重新打开目标 URL；
  2. 点「取消」：不杀任何进程，直接放行原始跳转；
  3. 30 秒无操作自动收起弹窗（不跳转），避免临时窗口残留。

Preferences 冷启动 → 导航栈全新构建 → Revamp 的收纳布局照常生效 → QuickPrefs 的目标页能正确进入。
两个插件原有功能全部保留，互不覆盖、互不删除。

> 变更（v0.2.5）：修复「弹窗点确认后闪退」。v0.2.4 弹窗已正常出现，但点「注销并跳转」后日志显示
> REOPEN → Preferences 冷启动重发 `prefs:` / `Prefs:root=...` → 又被本补丁拦截 → 再弹窗、再 kill、
> 再 reopen，形成死循环，Preferences 被反复 `SIGKILL` 最终崩溃。现改为：确认 reopen 前写一个带时间戳
> 的跨进程放行标记 `QPSRCompat.skip`，Preferences 侧 `processURL:` 在 6 秒窗口内直接放行冷启动 URL
> （日志 `SKIP(reopen) ... -> passthrough`），窗口过期后恢复正常拦截；同时裸 `prefs:`（无 root/path）
> 不再拦截。死循环消除，点一次确认只 kill/reopen 一次。
>
> 变更（v0.2.4）：修复「v0.2.3 仍不弹窗 + 删后台后进不去插件面板」。反汇编确认：QuickPrefs 自己
> 也 hook 了 `_openURL:` 并保存原始 IMP 直接调用，把 v0.2.3 的 `_openURL:` hook 绕过了；设置内
> 跳转真正走系统 `PSURLManager -processURL:animated:fromSearch:withCompletion:`（QuickPrefs 与
> SettingsRevamp 都依赖它，绕不过）。现改为：Preferences 侧 hook `PSURLManager` 的该方法拦截，
> **不再 hook `_openURL:`**（那会误拦打开偏好面板自身的 prefs: URL，导致进不去插件设置页）；
> SpringBoard 侧保留 `_openURL:` 处理 3D Touch 跳转。日志 `psurl=YES` 表示原始 IMP 已保存。
>
> 变更（v0.2.3）：双进程注入，Preferences 拦到 URL 后经 Darwin 通知转交 SpringBoard 弹窗、
> 杀进程、重开，并加 2.5 秒超时兜底防止跳转丢失。
>
> 变更（v0.2.0）：跳转不再自动注销，改为弹出确认框由用户确认。
>
> 变更（v0.2.2）：修复偏好面板点击说明文字闪退。iOS 15 上 `PSStaticTextCell`
> 点击时 `PSListController` 默认 `didSelect` 会对无 action 的 specifier 抛异常 → 设置闪退。
> 说明文字改为 `PSGroupCell` 的 `footerText`（不可点），控制器同时捕获 didSelect 异常兜底。
> 面板侧日志也写入 `QPSRCompat.log`，带 `PREFS` 前缀。
>
> 变更（v0.2.1）：
> - **去掉安装后自动 respring**：`postinst` 不再 `killall -9 SpringBoard`，
>   Makefile 也不设 `INSTALL_TARGET_PROCESSES`。装完不会自动注销，是否注销由你决定
>   （若要让 hook 立即生效，手动 respring 一次；或在 Sileo 里点注销）。
> - **修复设置里找不到入口**：偏好面板改为编译真实 bundle dylib
>   （`QPSRCompatPrefs/QPSRCompatListController.m`，`NSPrincipalClass=QPSRCompatListController`），
>   入口 plist 恢复 `isController=true` + `detail`。之前纯 plist bundle 没有可执行文件，
>   iOS 15 报「未能找到其可执行文件的位置」，入口直接不显示。

### 为什么杀进程与弹窗放在 SpringBoard

- **SpringBoard**：跳转 URL 的最终打开在这里，杀 Preferences 时不会误伤自身；URL 交给系统正常
  流程打开，等价于用户冷启动设置，兼容性最好。确认框也在这里弹出。
- **Preferences（只拦截、不杀进程）**：设置内发起的跳转必须在这里才能拦到，但绝不在进程内部
  把自己 kill 掉再 reopen——那样会中断当前调用栈，且容易与 QuickPrefs 的 Path Finder hook 形成
  循环跳转。因此 Preferences 侧只做「拦截 + 转发 + 超时兜底」，杀进程与重开全部交给 SpringBoard。

### 方案 B（进阶，已放弃）

设想协调两者 hook 顺序做路由代理兼容，保证 Revamp 收纳布局与 QuickPrefs 路由都正常。
但两者对 `PSURLManager` / specifier 的改写层次不同，代理层难以稳定兜住所有 iOS 15 路由分支，
更容易翻车，故不采用，只用 A。

## 功能与开关

- 偏好设置 →「QPSR 跳转兼容」→「启用跳转兼容」开关（默认开启）。
  - 开关存于 `com.netskao.qpsrcompat` 域的 `Enabled` 键。
  - 关闭后补丁对 `prefs:` URL 完全放行，恢复两个插件原始行为。
- 日志文件：`/var/mobile/Library/Caches/QPSRCompat.log`（另有 Media / /tmp / jb 路径副本）。
  关键字：`CTOR ... role=PREFS/SB`（进程与角色）、`INTERCEPT(PREFS-PSURL)`、`INTERCEPT(SB)`、
  `SKIP(reopen)`（放行冷启动 URL，防止循环）、`NOTIFY recv`、`ALERT SHOWN`、`ALERT CONFIRM`、
  `ALERT CANCEL`、`ALERT TIMEOUT`、`FORWARD TIMEOUT`、`KILL`、`REOPEN`、`DIRECT`。
  验证 v0.2.5 修复：点一次确认后应只有**一组** `KILL` + `REOPEN`，随后出现 `SKIP(reopen)` 放行；
  不应再有第二组 `ALERT SHOWN` / `KILL`（那说明仍在循环）。
- RootHide 权限适配：确认注销后 kill 优先按 PID 发信号，失败回退 `killall`；**kill 失败也继续尝试跳转**，
  绝不阻断功能。

## 图标

偏好面板图标位于 `QPSRCompatPrefs.bundle/icon.png`（含 @2x / @3x），图案为白色双向箭头 ⇄，
表示「跳转 / 切换」。由 `tools/make_icon.py` 生成，可重新生成：

```sh
python3 tools/make_icon.py layout/Library/PreferenceBundles/QPSRCompatPrefs.bundle
```

偏好入口 plist 用 `icon` 键引用图标，并配置 `isController=true` + `detail=QPSRCompatListController`。
**前提**是 bundle 必须编译出真实可执行文件 `QPSRCompatPrefs`（Info.plist 的 `NSPrincipalClass`
指向面板类）。只有 plist、没有可执行文件的 bundle 在 iOS 15 会报「未能载入软件包 / 未能找到其
可执行文件的位置」，且入口不显示——这是 v0.2.1 修复的问题。

## 风险备注

私有 URL（`prefs:root=...&path=...`）属于私有 API，苹果调整设置路由后可能失效。
届时只需修改 `Tweak.x` 里的 URL 拼接/识别逻辑，不影响其他功能，也不影响两个原插件。

## 工程文件

- `Tweak.x` — 核心 hook（SpringBoard + Preferences 双进程）
- `Makefile` — arm64e / rootless / roothide scheme + 面板子工程
- `control` — 包元数据与依赖
- `QPSRCompat.plist` — filter，同时注入 `com.apple.springboard` 与 `com.apple.Preferences`
- `layout/Library/PreferenceLoader/Preferences/QPSRCompatPrefs.plist` — 设置入口（icon + detail）
- `QPSRCompatPrefs/` — 偏好面板子工程（编译真实 bundle dylib）
  - `QPSRCompatListController.m` — 面板控制器（PSListController 子类）
  - `Resources/Info.plist` — `CFBundleExecutable` + `NSPrincipalClass`
  - `Resources/Root.plist` — 开关配置
  - `Resources/icon*.png` — 跳转图标
- `tools/make_icon.py` — 图标生成脚本
- `build-qpsr.yml` — GitHub Actions 编译脚本
