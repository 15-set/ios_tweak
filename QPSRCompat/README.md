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

不修改任何设置内部导航控制器 / push 逻辑。只在 **SpringBoard** 侧拦截 QuickPrefs 发出的
`prefs:` 私有 URL：

1. 跳转前弹出确认框（标题「QPSR 跳转兼容」），由用户决定是否注销「设置」；
2. 点「注销并跳转」：关闭 Preferences（按 PID `SIGKILL`，失败回退 `killall`）→ 短暂延时 0.45s
   → 用保存的原始 `-[UIApplication _openURL:]` IMP 重新打开目标 URL；
3. 点「取消」：不杀任何进程，直接放行原始跳转；
4. 30 秒无操作自动收起弹窗（不跳转），避免临时窗口残留。

Preferences 冷启动 → 导航栈全新构建 → Revamp 的收纳布局照常生效 → QuickPrefs 的目标页能正确进入。
两个插件原有功能全部保留，互不覆盖、互不删除。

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

### 为什么注入 SpringBoard 而不是 Preferences

- **SpringBoard（采用）**：跳转 URL 从这里发出，在这里拦截是「发起侧」，杀 Preferences 时不会误伤
  自身；URL 交给系统正常流程打开，等价于用户冷启动设置，兼容性最好。确认框也在这里弹出。
- **Preferences（未采用）**：补丁若注入设置进程，需要在进程内部把自己 kill 掉再 reopen，
  当前调用栈会被中断，且容易与 QuickPrefs 在设置内的 Path Finder hook 形成循环跳转，风险高。
  仅在必须捕获「设置进程内部发起的跳转」时才考虑，本场景不需要。

### 方案 B（进阶，已放弃）

设想协调两者 hook 顺序做路由代理兼容，保证 Revamp 收纳布局与 QuickPrefs 路由都正常。
但两者对 `PSURLManager` / specifier 的改写层次不同，代理层难以稳定兜住所有 iOS 15 路由分支，
更容易翻车，故不采用，只用 A。

## 功能与开关

- 偏好设置 →「QPSR 跳转兼容」→「启用跳转兼容」开关（默认开启）。
  - 开关存于 `com.netskao.qpsrcompat` 域的 `Enabled` 键。
  - 关闭后补丁对 `prefs:` URL 完全放行，恢复两个插件原始行为。
- 日志文件：`/var/mobile/Library/Caches/QPSRCompat.log`（另有 Media / /tmp / jb 路径副本）。
  关键字：`CTOR`、`INTERCEPT`、`ALERT SHOWN`、`ALERT CONFIRM`、`ALERT CANCEL`、`ALERT TIMEOUT`、
  `KILL`、`REOPEN`、`DIRECT`。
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

- `Tweak.x` — 核心 hook（SpringBoard）
- `Makefile` — arm64e / rootless / roothide scheme + 面板子工程
- `control` — 包元数据与依赖
- `QPSRCompat.plist` — filter，只注入 `com.apple.springboard`
- `layout/Library/PreferenceLoader/Preferences/QPSRCompatPrefs.plist` — 设置入口（icon + detail）
- `QPSRCompatPrefs/` — 偏好面板子工程（编译真实 bundle dylib）
  - `QPSRCompatListController.m` — 面板控制器（PSListController 子类）
  - `Resources/Info.plist` — `CFBundleExecutable` + `NSPrincipalClass`
  - `Resources/Root.plist` — 开关配置
  - `Resources/icon*.png` — 跳转图标
- `tools/make_icon.py` — 图标生成脚本
- `build-qpsr.yml` — GitHub Actions 编译脚本
