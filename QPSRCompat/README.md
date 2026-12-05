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

### 方案 A（已实测否决，v0.2.x 曾采用）

杀掉 Preferences 再冷启动目标页，试图重建导航栈。真机日志（v0.2.5 的 43-69 行）证实此路不通：

- 重启后 Revamp 照样重新注入、重新 hook、重新收纳 specifier，冲突依旧 —— 日志第 69 行
  `SKIP(reopen) Prefs:root=Tweaks -> passthrough` 显示 URL 原样放行后系统仍定位失败；
- QuickPrefs 冷启动重放历史 URL 队列（General → BATTERY_USAGE → Tweaks），每次重放又被本补丁拦截，
  → 再弹窗、再 kill、再 reopen，Preferences 被反复 `SIGKILL`，最终闪退。

结论：**重启解决不了这个冲突，反而制造闪退**。v0.3.0 起彻底移除 kill/reopen/弹窗/拦截。

### 方案 B（当前方向，取证中）

冲突的真正层次是 **specifier identifier**，不是路由 URL：

- QuickPrefs 用 `prefs:root=<页面ID>&path=<子页ID>` 跳转，页面 ID 来自它 Path Finder 读到的
  specifier identifier（二进制串 "This is the identifier of this page/subpage..."；日志里的
  `Tweaks`、`Tweaks#572`、`BATTERY_USAGE`、`STORAGE_MGMT` 都是这种 ID）。
- Revamp hook `PSListController` 的 `specifiers` / `setSpecifiers:` / `processSpecifiers:` /
  `splitSpecifiers:sIndex:tIndex:specifierCount:` / `insertNewSpecifiers`，把 specifier 收纳重组，
  **改掉了 QuickPrefs 保存的那套 identifier** → 用旧 ID 定位失败 → 卡在设置一级页。
- 跳系统 `BATTERY_USAGE` 正常、跳被收纳的 Tweaks 页失效，正好印证。

Revamp 符号被 strip、hook 到系统类，静态逆向拿不到「改成了什么」。因此 v0.3.0 先做**零干扰 +
运行时取证**：所有 URL 原样放行（不再闪退），同时 dump 出 Revamp 重组后的真实 identifier 列表；
拿到日志后再做精确的路由代理修复（把 QuickPrefs 的旧 ID 映射到收纳后的新 ID）。

> 变更（v2.8.8）：回退 v2.8.7 的 `DROP path replay`。42.log 证实一刀切丢弃带 path 页误伤了
> 「点存储打开」：pid=91313 带 `%23` 目标正常打开；而 pid=91309/91314/91315 的 `%23` 目标
> 冷启动时根本没送达 Preferences，只剩系统恢复的无标记存储页，被 v2.8.7 DROP 后进程直接没下文
> （91314/91315 无后续、91309 拖到 6.273s 才 PASSTHRU）。根源是 SpringBoard 意图捕获失效
> （`intentHooks=18` 但 `SB INTENT` 0 次），没有权威信号判断用户点电池还是存储，靠 `%23` 猜
> 必然顾此失彼。查证 QuickPrefs 开源实现（github.com/yur1xpp/QuickPrefs）：它用
> `[[UIApplication _openURL:]]` 打开 `prefs:root=...&path=...`，`%23` 只是系统百分号编码产物，
> 并非可靠指纹。本版回到最小干预：带 path 页恢复原样放行（`KEEP path target`），让系统自己
> 完成跳转，仅保留真正有效的 `SKIP duplicate realtime` 去重。代价是恢复 v2.8.6 偶发的
> 「点电池跳存储」，但保证电池/存储/Tweaks 子页这些原本正常的目标都能打开。面板保持移除。
>
> 变更（v2.8.7）：41.log 两个决定性证据 —— ①整份日志 `SB INTENT` 出现 **0 次**、
> `AUTO_OPEN intent=NO launch=NO`：SpringBoard 侧外部意图捕获全程失效，插件只能靠 URL 形态判目标；
> ②真实快捷指令目标一律带 `%23`（`BATTERY_USAGE%23-85` / `General%23-85&path=STORAGE_MGMT%23-85`），
> 恢复页一律不带。**点A跳B**：pid=91177 裸 `prefs:` 后紧跟无 `%23` 的
> `prefs:root=General&path=STORAGE_MGMT`（状态恢复上一页），旧 `KEEP path target` 无条件放行 →
> fire 存储，点电池却跳存储。本版改为 `DROP path replay`（无 `%23` 且无 fresh intent 一律丢弃），
> 耐心等真正 `%23` 目标。**跳两次**：pid=91003/91058 窗口内 `DELAY fire` 后同一目标 3~7 秒被
> 再次投递又 `REALTIME fire`，本版 8s 内同目标去重（`SKIP duplicate realtime`）。电池主页大写页
> 兜底不在 AUTO_OPEN 分支，未受影响。面板保持移除。
>
> 变更（v2.8.6）：40.log 中 v2.8.5 纯只读面板（无开关/无按钮/不写偏好/无 `didSelect`）加载后，
> 左滑返回退出时 Preferences 仍换 PID，且连 `EXCEPTION caught` 都没有 —— 说明崩溃在自定义
> `PSListController` 面板的退出/销毁路径，改面板代码无解。按用户选择：**彻底移除偏好面板 bundle
> 与 PreferenceLoader 入口**，设置里不再显示本插件页，从根上消除「打开插件→左滑退出」闪退。
> 使用说明移到 control 的 Description（Sileo 简介）。跳转逻辑（双进程注入、PSURLManager hook、
> `%23` 权威目标、电池主页放行、防粘页、0.35s fire）完全不变。
>
> 变更（v2.8.5）：39.log 中 v2.8.4 点开关已不崩（连点三次 `nav toggle done` 都写出、状态正确保存），
> 但退出设置时 Preferences 仍换 PID —— iOS 15 + SettingsRevamp 下只要 Preferences 发生偏好写入/交互，
> 最终仍会在退出/重载路径触发 block-as-array 崩溃。按用户选择：偏好面板改为**纯只读说明页**
> （无开关、无按钮、不写偏好、不实现 `didSelect`、cell 全关交互），插件**默认常开**
> （Tweak 侧 `QPEnabled` 恒 YES，忽略历史残留值），停用只需卸载插件。跳转逻辑不变。
>
> 变更（v2.8.4）：38.log 中 v2.8.3 的 `nav toggle -> OFF (sync=1)` 写出且新进程 `enabled=NO`，
> 证明按钮点击与偏好写入都成功；崩溃发生在写入之后的 UI 更新（改按钮标题 / 改 cell 文字触发
> UIKit 重绘，iOS 15 + SettingsRevamp 下 block-as-array）。本版点击只写偏好 + 打日志后立刻返回，
> 按钮标题固定「切换开关」，状态在下次进入页面时读取显示；跳转逻辑不变。
>
> 变更（v2.8.3）：37.log 中 v2.8.2 面板已加载并渲染开关行（`specifiers loaded` / `toggle row rendered`），
> 但点击后连 `didSelect` 第一行日志都没写出就换新 PID —— 崩溃在 iOS 15 + SettingsRevamp 下的
> cell 选中/取消选中事件分发（内部把 block 当数组访问），根本进不到点击处理。本版关闭所有 cell
> 交互、不实现 `didSelect`，开关移到导航栏右上角按钮（`已开启 / 已关闭`），走完全不同的事件通道；
> 跳转逻辑不变。设置页提示改为「点右上角按钮切换」。
>
> 变更（v2.8.2）：36.log 证明 v2.8.1 的自定义 `UISwitch` 虽已挂载（`PREFS custom switch attached`），
> 但点它时连 `custom toggle` 日志都没写出，Preferences 直接换新 PID —— 崩溃发生在 `UISwitch`
> 触控事件分发内部，不是偏好写入。本版连 `UISwitch` 也不用：静态文字行显示
> 「已开启 / 已关闭」，点这一行由面板 `didSelect` 直接读写偏好且不调 super；跳转逻辑不变。
>
> 变更（v2.8.1）：修复插件设置页点「启用兼容与诊断」闪退。iOS 15 + SettingsRevamp 下
> `PSSwitchCell` 的 cell 绑定/选择路径会抛 `__NSMallocBlock__ objectAtIndex:`。Root.plist 改用
> `PSStaticTextCell` 占位，面板控制器自己挂 `UISwitch` 并读写
> `com.netskao.qpsrcompat / Enabled`；跳转逻辑（电池主页放行、`%23` 权威目标、防粘页）不变。
>
> 变更（v2.1.0）：修复「点电池什么也不跳 / 杀后台删设置后卡一级菜单」。
> QPSRCompat-26.log pid=84331/84336/84341：电池快捷指令发的是【大写系统页】
> `Prefs:root=BATTERY_USAGE`（无 `%23`、无 path），冷启窗口内经 `prefs:` → `AUTO_OPEN`
> 后被 v1.9 起的「%23 唯一指纹」判据当自动重放 `DROP auto-replay`，页面卡在一级菜单。
> 大写 `Prefs:root=Tweaks` 是手动开设置的自动重放噪音（必须继续 DROP），两者同为大写的
> 无 `%23`/无 path 页，只能按 root 值区分。本版新增 `QPIsUpperSystemTarget`：大写
> `Prefs:root=<具体系统 pane>` 视为真实目标放行（`KEEP upper system target` + `TARGET lock`
> + 延迟 fire），只有 `root=Tweaks` 继续 DROP；已锁定真实目标后噪音 DROP 不再作废它的 hold。
> v2.0 防乱跳、v1.2 深层 path、v1.1 存储页与零干扰基线全部保留。
>
> 变更（v2.0.0）：修复「有时候乱跳」。QPSRCompat-25.log pid=82575：
> `prefs:root=Tweaks%23-85` 窗口内 fire（正确落到 Tweaks），4 秒后小写无 `%23` 的
> `prefs:root=General&path=STORAGE_MGMT`（iOS 状态恢复页）被窗口外宽松判据
> `QPIsRealExternalJump`（小写+body 即算真实跳转）当成新跳转 `REALTIME fire`，
> 把页面顶到存储 —— 这就是「跳完目标又跳到别的页」。三个根因：窗口外判据不含 `%23`
> 指纹、抑制窗口仅 0.5s 够不到 4s、窗口内 fire 不更新 `QPLastRealJump` 使抑制从未激活。
> 本版把窗口外 REALTIME 与分支3抑制统一到 `%23` 指纹（`QPIsQuickPrefsTarget`），
> 窗口内 fire 也写时间戳，抑制窗口延长到 6s，且只拦「小写 prefs: 无 `%23`」恢复页，
> 大写 `Prefs:` 用户前台点击照常 PASSTHRU。Sileo 详情同步精简为一行功能说明。
>
> 变更（v1.9.0）：一次收敛「有时失效」的最后一个漏点。QPSRCompat-24.log pid=82295 决定性证据：
> 真实目标 `prefs:root=BATTERY_USAGE%23-85` 先 hold(seq=1)，1ms 后状态恢复的上一页
> `prefs:root=General&path=STORAGE_MGMT`（小写、无 `%23`）也 hold(seq=2) 并成为最后一条，
> fire 存储、把电池 supersede 掉。根因是 v1.8 的「真实目标」判据只看大小写，小写无 `%23`
> 的恢复页被误当成第二个真实目标。本版把真实目标统一为唯一权威指纹＝小写 `prefs:` + body
> 带 `%23` 数字标记（`QPIsQuickPrefsTarget` / 日志 `TARGET lock`）；窗口内一旦锁定真实目标，
> 后续任何无标记 URL（大写 `Prefs:` 与小写无 `%23` 恢复页）一律 `SKIP replay`，不再参与
> 「最后一条胜出」竞争。窗口外同步放行 `REALTIME fire` 已验证成功故保留不动，零回归。
> v1.2 深层 path、v1.1 存储页、DROP auto-replay、零干扰基线全部保留。
>
> 变更（v1.8.0）：修复「还是有时候失效」。QPSRCompat-23.log 暴露两个机制：
>
> **① 窗口内真实目标被状态恢复页覆盖**：`prefs:root=BATTERY_USAGE%23-85` 先 hold(seq=1)，
> 1ms 后大写 `Prefs:root=Tweaks`（iOS 恢复的上一页）hold(seq=2)，"最后一条胜出"结果 fire 了
> Tweaks。82059/82067/82068/82070 全部跳错页，只有恢复页恰等于目标页时才看着成功。
> 本版窗口内一旦捕获小写真实目标，后续大写 `Prefs:` 直接 `SKIP replay`，不参与竞争。
>
> **② 窗口外 delay 在频繁杀后台时不执行**：23.log 有 4 次 `DELAY real hold`，仅 1 次 fire，
> 失败三次后面紧跟新进程 CTOR（进程活不到 0.45s block 到期）。本版窗口外真实跳转改为
> 同步立即放行（`REALTIME fire`），URL 不依赖 runloop 立刻送出；紧随的大写恢复页用
> `QPLastRealJump` 时间戳在 0.5s 内 `SKIP replay-after-real` 抑制。窗口内 delay 保留供
> Revamp 注入。v1.2 深层 path、v1.1 存储页、DROP auto-replay、零干扰基线全部保留。
>
> 变更（v1.7.0）：修复「跳转一频繁就不行」。QPSRCompat-22.log 的决定性证据：成败分界
> 不是「是不是冷启动」，而是**有没有延迟** —— 冷启窗口内（t<1.5s）的
> `prefs:root=Tweaks%23-85` 走 `DELAY hold → fire` 全部成功；同类真实目标落在窗口外
> （t=3.628 / 4.515 / 7.381 / 36.570）走 `PASSTHRU` 零延迟，全被打回一级菜单。进程一旦
> 存活超过 1.5 秒，后续每次外部跳转都零延迟放行，Revamp 面板重组 / 状态恢复随即用一级
> 菜单覆盖目标页。v1.6.0 的启动参数取证也已证伪（22.log 全部 `delegateHooks=0/0`、零
> `LAUNCH option`）。
>
> 本版改为按 **URL 指纹**判定真实外部跳转：**小写 `prefs:` + body**（大写 `Prefs:` 是
> 系统内部重放，22.log 全部 DROP 样本均为大写）。这类跳转无论进程存活多久，都做短延迟
> 放行：窗口内沿用原逻辑等到窗口末尾；窗口外固定 0.45s（日志 `DELAY real hold/fire`）。
> 独立的 `QPRealSeq` 序号保证连续跳转只放最后一次（`DELAY real superseded`），前台点击
> 会 `CANCEL stale real` 作废尚未 fire 的旧目标，杜绝「点完后又被旧跳转顶回」。v1.2 深层
> path、v1.1 存储页、DROP auto-replay、裸 prefs: AUTO_OPEN、零干扰基线全部保留。
>
> 变更（v1.6.0）：改从**设置进程自己的启动参数**取外部跳转意图。QPSRCompat-21.log 里
> `URLHOOK UIApplication 7 / LSApplicationWorkspace 7`、`intentHooks=18`，却仍无一条
> `SB INTENT` —— SpringBoard 侧这些 URL 方法一个都没被调用，继续加 hook 没有意义。
> 外部 URL 冷启动的权威信号其实在 `application:didFinishLaunchingWithOptions:` 的
> launchOptions（`UIApplicationLaunchOptionsURLKey`），手动点图标启动则没有。
> 本版 hook `-[UIApplication setDelegate:]` 拿到真实 AppDelegate，再 hook 它的
> `application:didFinishLaunchingWithOptions:` 与 `application:openURL:options:`，记录启动 URL
> （日志 `LAUNCH option` / `LAUNCH openURL`）；冷启裸 `prefs:` 之后若有带 body 的启动 URL，
> 用 `ADOPT launch intent` 合成外部意图，走 v1.3 的 `KEEP external` / `FIRE external fallback`。
> 手动点设置图标没有启动 URL，仍 DROP 内部重放。另修正 Preferences 侧 CTOR 版本字符串
> （21.log 里误打 v1.4.0，实为漏改字面量）。v1.5 的 SpringBoard hook 与 `URLMETHOD` /
> `STACK` 取证、v1.3 的意图判定全部保留。
>
> 变更（v1.5.0）：按真机 `URLMETHOD` 清单全量 hook SpringBoard 侧 URL 发起口。
> QPSRCompat-20.log 打印出的真实 selector 与 v1.4.0 假设的不一致：UIApplication 上是
> `openURL:withCompletionHandler:`、`_openURL:originatingView:options:completionHandler:`、
> `_openURL:options:openApplicationEndpoint:completionHandler:`、`_applicationOpenURL:payload:`；
> LSApplicationWorkspace 上是 `openURL:withOptions:`、`openURL:withOptions:error:`、
> `openURL:configuration:completionHandler:`、`_sf_openURL:withOptions:completionHandler:`。
> v1.4.0 hook 的 `openURL:options:error:` 等根本不存在，所以仍零 `SB INTENT`。
> 同时 `STACK ambiguous-no-path` 证实无 path 的 `Prefs:root=Tweaks` 经 `_CFXNotificationPost`
> 在 Preferences 进程内部发出，属于状态恢复/自动重放；真实快捷跳转指纹是
> `prefs:root=Tweaks%23-85`（81231 成功 fire）。本版把上述 selector 全量 hook，按类分别
> 保存 orig IMP，确保外部 `prefs:` 意图一定落进标记文件；无标记继续 DROP 内部重放。
> v1.4 的 `URLMETHOD` / `STACK` 取证与 v1.3 的意图判定、`FIRE external fallback` 全部保留。
>
> 变更（v1.4.0）：补齐外部跳转意图的捕获口。QPSRCompat-19.log 里 `intentHooks=3` 说明
> v1.3.0 的三个公开 `openURL` hook 都装上了，但整份日志没有一条 `SB INTENT`，所有
> `INTENT load - fresh=NO` —— QuickPrefs 发起跳转走的不是公开 `openURL:`，而是私有
> `-[UIApplication _openURL:]` 及其下游 LaunchServices。结果无 path 的 `Prefs:root=Tweaks`
> 仍被 DROP（80625/80630），带 path 的电池/存储照常放行，正好对应「冷启 Tweaks 跳不了，
> 其他俩能跳」。
> 本版在 SpringBoard 增加 `-_openURL:`、`-_openURL:options:`、
> `LSApplicationWorkspace -openURL:options:error:` / `-openURL:options:completionHandler:`
> 的 hook；启动时把 UIApplication / LSApplicationWorkspace 上所有含 URL 的 selector
> 打成 `URLMETHOD` 日志；Preferences 侧对「裸 prefs: 后的无 path 目标」打 `STACK` 调用栈。
> 若下一版仍无 `SB INTENT`，就能凭 `STACK` 直接定位真实发起者，不再盲猜。v1.3.0 的意图标记
> 判定与 `FIRE external fallback` 兜底全部保留。
>
> 变更（v1.3.0）：修复「冷启动只能跳一次，第二次只到一级设置菜单」。QPSRCompat-18.log
> 里失败进程（pid=80059/80060）都是裸 `prefs:` 开头，后面只有无 path 的 `Prefs:root=Tweaks`，
> 被 v1.1 的「无 path 一律 DROP」当成自动重放丢掉；而这与「手动点设置图标后 QuickPrefs
> 自动重放」在 Settings 进程可见信号上完全相同，继续靠 URL 猜没有出路。
> 本版改为从 **SpringBoard 侧取证**：hook `UIApplication -openURL:`、
> `-openURL:options:completionHandler:` 与 `LSApplicationWorkspace -openURL:`，把外部
> `prefs:` 跳转意图写入 `/var/mobile/Library/Caches/QPSRCompat.intent`（带 CFAbsoluteTime）。
> Preferences 冷启 `%ctor` 读取该标记，只认「记录时间早于本进程启动 3 秒内」的意图：
> - 有标记：裸 `prefs:` 后的无 path 目标记 `KEEP external` 正常 `hold → fire`；
> - 无标记：维持 v1.1 的 `DROP auto-replay`，手动开设置不会自己跳 Tweaks；
> - 有标记但目标 URL 始终没送到 Preferences：窗口末尾 `FIRE external fallback` 直接跳标记 URL，
>   `QPStartupFired` 防止与正常目标重复跳。
> 手动点设置图标不会触发 SpringBoard 的外部 `prefs:` 打开，因此不会重演 v1.0 的自动跳问题。
> 保留 v1.2 深层 path 修复、v1.1 存储页修复、v1.0 的 1.5s 提速与零干扰基线。
> 新增日志前缀：`SB INTENT` / `INTENT load` / `KEEP external` / `DELAY fallback hold` /
> `FIRE external fallback` / `FALLBACK superseded` / `FALLBACK skip`；`TRACE` 增加 `comp=` 字段。
>
> 变更（v1.2.0）：修复「深层 path 插件页跳不到」。QPSRCompat-17.log 出现全新深层 URL
> `prefs:root=Tweaks%232426&path=DismissAlert%23-85/选择APP%232426`，旧版 `%23` 剥离逻辑
> 从第一个 `%23` 一路删到结尾，把 path 削成 `DismissAlert`，丢掉 `/选择APP` 层级 → 跳不到目标子页。
> 本版改为**只删除 `%23` 后紧随的数字标记（可带负号），遇 `/` `&` 即停**，保留全部 path 层级：
> `DismissAlert%23-85/选择APP%232426` → `DismissAlert/选择APP`。日志标记 `REWRITE` 改为 `REWRITE2`，
> 可据此确认新逻辑生效及 path 层级是否完整。其余（1.5s 提速、冷启跳存储修复、state 判别、
> 零干扰基线）全部不变。
>
> **已知未决（待用户确认）**：17.log 中 pid=78913/78914 冷启动首条是带 path 的深层 URL、
> 无裸 `prefs:` 前缀，被当点击 `hold → fire`（用户报「手动开设置自动跳到杀后台前页面」）。
> 这类 URL 与用户主动点击（如 78925 存储）在可见信号上**不可区分**，强行 DROP 会重演 v1.0.0
> 误伤存储的老坑，故本版未改此逻辑，待确认现象后再定夺。
>
> 变更（v1.1.0）：修复 v1.0.0 对「冷启动跳存储」的误伤。QPSRCompat-16.log 里被 `DROP auto-replay`
> 的 3 条**全部**是 `prefs:root=General&path=STORAGE_MGMT`（存储页跳转）——v1.0.0 用裸 `prefs:` 一刀切
> 丢弃其后 URL，把合法跳转也丢了。而真正要丢的 15.log 75513 自动重放是**无 path** 的 `Prefs:root=Tweaks`。
> 两者区别就是 `&path=`。13.log 的 DUMP 早已证实 `path=STORAGE_MGMT` 能打开 `STStorageController`
> （iPhone储存空间页），URL 本身有效，纯粹被误丢。
>
> 本版收窄规则：裸 `prefs:` 后跟随的 URL **仅当无 path 才 DROP**（丢顶层自动重放）；
> 带 `&path=` 的子页目标（存储等）记 `KEEP path target` 放行，走正常 `DELAY hold → fire`。
> 1.5s 提速窗口、前台点击取消旧 hold（`CANCEL stale hold`）、%23 剥离、零干扰基线全部不变。
> 新日志前缀：`KEEP path target`。
>
> 变更（v1.0.0）：提速 + 修复「手动打开设置 app 延迟一会自己跳 Tweaks」。v0.9.0 已让杀后台冷启动
> 跳到正确位置（用户确认），但 QPSRCompat-15.log 暴露两个残留问题：
> 1. **慢**：启动窗口写死 3.0s，所有冷启动目标 URL 一律 hold 到 ≈3s 才 fire（日志 hold t≈0.07 → fire≈3s），
>    而 Revamp 实测远早于 3s 就绪 → 窗口缩到 **1.5s**，体感快一倍。
> 2. **手动开设置自己跳**：决定性证据是**裸 `prefs:` 是「手动打开设置」的指纹**——
>    pid=75512/75513 都以裸 `prefs:` 开头，其后跟随的 `Prefs:root=Tweaks` / `prefs:root=General...`
>    是系统自动重放；而所有用户点击跳转的进程（75460/75506/75515/75522/75524/75525）都没有裸 `prefs:`。
>    旧版只丢掉裸 `prefs:` 本身，却把其后重放 URL 当目标 hold 起来，3s 后 fire → 自动跳页。
>    另外 pid=75513 用户前台点击走 PASSTHRU 时未递增 seq，旧 hold 没被 supersede，于是 fire 又跳一次。
>
> 本版三处修复：
> 1. 窗口 `QP_STARTUP_WINDOW` 3.0 → **1.5**；
> 2. 冷启动窗口内出现裸 `prefs:` 时置 `QPAutoOpen` 标记，其后 `state != Active` 的带 root URL
>    判定为系统自动重放，`DROP auto-replay` 直接丢弃、不 hold 不 fire；
> 3. 前台点击 / 再次裸 `prefs:` 到来时递增 `QPStartupSeq`，作废尚未 fire 的旧 hold
>    （`CANCEL stale hold`），杜绝「点完后又自己跳」。
> 保留 v0.9.0 的 state 判别、%23 全量剥离、多条只放最后一条；零干扰基线不变。
> 新日志前缀：`AUTO_OPEN` / `DROP auto-replay` / `CANCEL stale hold`。
>
> 变更（v0.9.0）：基于 `applicationState` 精确放行。v0.8.0 诊断日志（QPSRCompat-13.log）给出决定性证据：
> 每条 URL 的 `applicationState` 干净区分来源——冷启动/自动重放全是 `state=2` 且在进程启动约 0.08 秒内到达
> （72954 的 `prefs:` 与 `Prefs:root=Tweaks` 都是 t≈0.08、state=2），用户前台点击全是 `state=0`
> （72955 的 Tweaks/BATTERY/General 都是 t=9s+、state=0）。`anim`/`fromSearch`/`completion` 三者
> 所有 URL 完全相同、无判别价值。而 72952 那条 `t=8.295 state=2` 是点开面板——进程已活 8 秒、Revamp
> 早就绪，故不能只看 state，要 state + elapsed 联判。
>
> 本版三条规则：
> 1. **冷启动窗口内的裸 `prefs:`（无 root/path）直接丢弃** —— 这就是「杀后台第一次只进设置一级菜单」的元凶；
> 2. **冷启动窗口内 `state != Active` 的带 root URL** —— Revamp 未注入完，延迟到窗口末尾放行；
>    窗口内多条用递增序号只放最后一条（用户最新意图），避免 v0.5.0 那种多条同时 fire 互相覆盖；
> 3. **前台点击 / 进程已稳定** —— 立即原样放行、零延迟。
> `%23` 失效后缀全量剥离（root+path）。零干扰基线不变：不杀进程、不弹窗、不 hook viewDidAppear、不闪退。
> 日志前缀 `CTOR` / `TRACE`（含 state）/ `REWRITE` / `SKIP_BARE` / `DELAY hold|fire|superseded` / `PASSTHRU`。
>
> 变更（v0.8.0）：零干扰来源诊断版。v0.5~v0.7 按「冷启动第几条 URL 是用户点击」推断，
> 被真机日志反复推翻：v0.6.0 把第一条当用户点击（实际是 QuickPrefs 自动重放的 Tweaks%23N）
> → 自动跳 Tweaks；v0.7.0 把第一条当自动重放丢弃（QPSRCompat-12.log 583/598 显示第一条其实是
> General / Tweaks 这类用户目标）→ 杀后台第一次只进设置一级菜单。**按到达顺序判别不可靠**。
> 本版彻底零干扰：所有 URL 立即原样放行，不延迟、不丢弃、不改写、不杀进程、不弹窗，
> 与未装补丁表现一致，绝不闪退。只新增来源诊断：`TRACE`（启动后时间、URL、anim/fromSearch、
> completion 类型、applicationState）与 `FRAME`（调用栈前 14 帧）。调用栈能直接显示这条 URL
> 是 QuickPrefs 发起、还是系统冷启动恢复路径，据此做最终精确版。
>
> **抓包步骤**（装后手动 respring 一次，开关保持开启）：
> 1. 打开设置 App，进入 QuickPrefs，`[清除日志]`（若有）或记下当前日志末尾位置；
> 2. **杀掉「设置」后台**，从 QuickPrefs 点一个目标（如 Tweaks）→ 这是「冷启动 + 用户点击」；
> 3. 再杀后台，手动打开「设置」App 不点任何东西 → 这是「冷启动 + 自动重放」；
> 4. 不杀后台，连续点几次不同目标 → 这是「稳定期 + 用户点击」；
> 5. 把 `QPSRCompat.log` 发回。重点看每组 `TRACE` 后紧跟的 `FRAME`：哪些帧含 `QuickPrefs`、
>    哪些是 `UIApplication`/`_restore`/`PSURLManager` 系统路径，以及 `completion` 是否 nil。
>
> 变更（v0.7.0）：修复「手动打开设置延时后自己跳 Tweaks」+「杀后台后跳任何目标都先去 Tweaks」。
> QPSRCompat-11.log 证实 v0.6.0 的假设错误：QuickPrefs 每次冷启动会自动重放一条
> `prefs:root=Tweaks%23数字`（554/560/566/578 行），它【永远是窗口内第一条】；用户真正点击的
> 目标在后面（562/568 行的 General），却被 v0.6.0 当噪音 DROP。结果既自动跳 Tweaks，
> 又让用户点的目标跳不到。本版改为：冷启动窗口内第 1 条无条件 DROP（自动重放）、
> 第 2 条视为用户真实点击并延迟到 Revamp 就绪后 fire、第 3 条及以后 DROP；稳定期立即放行。
> 日志新增 `DROP ... (auto #1)` / `DROP ... (tap #N)` / `hold ... (tap #2)`。零干扰基线不变。
>
> 变更（v0.6.0）：修复「杀后台后第一次跳转落到系统页（设置首页/电池页），要点第二次才正常」。
> QPSRCompat-10.log 证实：v0.5.0 虽已延迟放行，但 QuickPrefs 冷启动会一次性重放一批历史 URL
> （Tweaks → General/STORAGE_MGMT → BATTERY_USAGE，日志 503/505/507），三个被延迟到同一时刻
> fire（509-511），系统连续处理，最后一条 BATTERY_USAGE 覆盖前面 → 落到电池页。3 秒时 Revamp
> 已就绪（否则系统跳不到电池页），问题不是时机而是多 URL 同时放行互相覆盖。本版冷启动窗口内
> 只放行第一个 URL（用户真正点的目标，延迟到窗口末尾 fire），其余重放噪音直接 DROP；进程稳定后
> 所有 URL 立即放行、零延迟。日志新增 `DROP`。零干扰基线不变。
>
> 变更（v0.5.0）：修复「Tweaks 跳转仍卡一级页」+「电池页首次闪退」。QPSRCompat-9.log 证实：
> 同一个 `Prefs:root=Tweaks` 在 Preferences 进程刚启动时（491 行 CTOR 新进程 → 492-494 立刻跳转、
> 497 行又崩出新进程）卡一级页，进程稳定时（179/442 行）却能正常进 TweakController；电池页首次闪退
> 同理。根因是**启动瞬间 SettingsRevamp 尚未完成 specifier 注入/收纳**，此时 URL 到达即定位失败甚至崩溃。
> 本版对进程启动后 3 秒内的 `prefs:` URL 延迟到窗口末尾再调用系统原始 `processURL:`（用
> `MSHookMessageEx` 保存 orig IMP，保留全部参数与 completion），等 Revamp 就绪后再跳；稳定期零延迟。
> `%23` 后缀清理扩展到 root 与 path 全部参数。日志新增 `DELAY ... hold` / `DELAY fire`。
> 零干扰基线不变：不杀进程、不弹窗、不 hook viewDidAppear、不闪退。
>
> 变更（v0.4.0）：修复「QuickPrefs 跳转卡在设置一级页」。真机日志对比证实：
> `Prefs:root=Tweaks` 能进 Tweaks 页，而 `prefs:root=Tweaks%23-85` 卡在一级页 —— 唯一变量是
> `%23`。QuickPrefs 配置 ID 形如 `Tweaks#572`，`#` 被 URLFragmentAllowedCharacterSet 编码成
> `%23` 后拼进 `prefs:root`，iOS 把 `Tweaks%23572` 整个当页面 ID 查不到。本版在放行前删掉
> root 值里 `%23` 及其后的失效后缀，URL 还原为 `prefs:root=Tweaks`（已验证可正确跳转），
> 其他 `&path=` 参数与百分号编码原样保留。不杀进程/不弹窗/不闪退基线不变。日志新增 `REWRITE`。
>
> 变更（v0.3.1）：修复「点开本插件偏好面板闪退」。v0.3.0 为取证新增的全局
> `PSListController -viewDidAppear:` hook 会在偏好面板显示时调用 `[ctrl specifiers]`，
> 与 PreferenceLoader 加载 bundle 的流程冲突，导致点开「QPSR 跳转兼容」页面时 Preferences
> 直接闪退（日志里连面板的 `PREFS specifiers loaded` 都来不及写出）。取证目标已达成，
> v0.3.1 移除该全局 hook，只保留纯只读的 `ROUTE` 日志，面板恢复正常、不再闪退。
>
> 变更（v0.3.0）：方案 A 实测否决。彻底移除 kill/reopen/弹窗/拦截/Darwin 通知/skip 标记，
> 改为零干扰：`prefs:` URL 一律 `%orig` 原样放行，两个插件行为与没装补丁一致，绝不闪退、不循环。
> 新增 `DUMP` 诊断：hook `PSListController -viewDidAppear:`，页面显示后记录 Revamp 重组后的
> specifier identifier 列表（按 类名|标题|数量 去重）。日志前缀 `CTOR` / `ROUTE` / `DUMP`。
>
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

### 为什么 v0.3.0 不再拦截 / 不杀进程

真机日志证明拦截 + 重启只会死循环并闪退，且重启后 Revamp 重新收纳，冲突依旧。因此 v0.3.0
完全不碰跳转流程：`PSURLManager -processURL:` 只记录路由日志然后 `%orig` 原样放行，
`UIApplication _openURL:` 不再 hook。补丁对两个插件的功能零影响，也不再有任何闪退风险。
诊断改为 hook `PSListController -viewDidAppear:`，在页面显示后读取并 dump 它自己的 specifier 列表
（此时拿到的是 Revamp 重组后的真实值）。

### 方案 B（当前方向：先取证，再精确修复）

协调两者 hook 的目标是让 Revamp 收纳布局与 QuickPrefs 路由都正常。真正障碍是 Revamp 改了
specifier identifier，而其符号被 strip、hook 到系统类，静态逆向拿不到映射关系。所以分两步：
1. **v0.3.0（本版）**：零干扰运行 + `DUMP` 日志取证，拿到收纳后的真实 identifier 列表；
2. **下一版**：据日志把 QuickPrefs 的旧 ID 映射到 Revamp 的新 ID，在路由层精确代理。

## 功能与使用

- **v2.8.6 起不再有设置面板 / 开关**：插件默认常开，安装即生效，无需任何设置；
  要停用请直接卸载插件。之前 iOS 15 + SettingsRevamp 下自定义面板在退出/销毁路径会闪退，
  故移除面板入口，从根上消除该问题。使用说明见 Sileo 简介（control Description）。
- 快捷指令目标请选**具体子页面**（某个设置项或插件的具体选项），不要选 Tweaks 插件总列表页，
  否则冷启动会把它当「上次停留页」恢复，导致卡一级菜单或跳错页；选具体子页即可稳定直达。
- 日志文件：`/var/mobile/Library/Caches/QPSRCompat.log`（另有 Media / /tmp / jb 路径副本）。
  关键字：
  - `CTOR QPSRCompat v0.3.1` — 补丁加载；
  - `ROUTE <url>` — 每次 `prefs:` 路由（原样放行）。
- **取证结论（v0.3.0 DUMP 已完成）**：Revamp 收纳后，Tweaks 页的 specifier identifier 变成了
  插件显示名（如 `电池周期` / `QPSR 跳转兼容` / `QuickPrefs`），而 QuickPrefs 保存的旧 ID 是
  `Tweaks#572` / `Tweaks#-85` 这类 —— ID 体系被换掉，故用旧 ID 定位失败、卡在设置一级页。
  这是下一版「精确路由代理」的依据；v0.3.1 不再写 DUMP（该 hook 正是面板闪退根因）。

## 图标（历史）

v2.8.6 起已移除偏好面板与入口，不再需要图标。`QPSRCompatPrefs/` 子工程与 `tools/make_icon.py`
保留在源码里仅供历史参考，不参与编译（`Makefile` 已去掉 `SUBPROJECTS`）。

历史背景：面板图标原位于 `QPSRCompatPrefs.bundle/icon.png`（含 @2x / @3x），图案为白色双向
箭头 ⇄，表示「跳转 / 切换」，由 `tools/make_icon.py` 生成。偏好入口 plist 需配置
`isController=true` + `detail=QPSRCompatListController`，且 bundle 必须编译出真实可执行文件
（Info.plist 的 `NSPrincipalClass` 指向面板类）才显示——这套机制在 iOS 15 + SettingsRevamp 下
退出时会崩，v2.8.6 已整体移除。

## 风险备注

私有 URL（`prefs:root=...&path=...`）属于私有 API，苹果调整设置路由后可能失效。
届时只需修改 `Tweak.x` 里的 URL 拼接/识别逻辑，不影响其他功能，也不影响两个原插件。

## 工程文件

- `Tweak.x` — 核心 hook（SpringBoard + Preferences 双进程）
- `Makefile` — arm64e / rootless / roothide scheme（v2.8.6 起无面板子工程）
- `control` — 包元数据与依赖；Description 含使用说明（Sileo 简介）
- `QPSRCompat.plist` — filter，同时注入 `com.apple.springboard` 与 `com.apple.Preferences`
- `QPSRCompatPrefs/` — 【历史，v2.8.6 起不参与编译】旧偏好面板子工程源码，仅留档
- `tools/make_icon.py` — 【历史】图标生成脚本
- `build-qpsr.yml` — GitHub Actions 编译脚本
