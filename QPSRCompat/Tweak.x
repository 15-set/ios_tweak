// QPSRCompat.xm — QuickPrefs × SettingsRevamp 跳转兼容补丁（v2.8.8 · 回退误伤，恢复到最小干预）
//
// ===== v2.8.8：回退 v2.8.7 的 DROP path replay（42.log 证实误伤存储）=====
//   42.log：v2.8.7 为修 41.log「点电池跳存储」，把裸 prefs: 后无 %23 的带 path 页一律 DROP。
//   但点存储时快捷指令的 %23 目标经常压根没送达 Preferences（冷启动被系统吞掉），
//   只剩系统恢复的无标记存储页 —— 被 DROP 后就打不开：pid=91314/91315 直接没了下文，
//   pid=91309 拖到 6.273s 才由窗口外 PASSTHRU 原样放行。用户原始状态（只装 QuickPrefs +
//   SettingsRevamp、不装本插件）电池/存储本就能跳，只有 Tweaks 总页/下一级跳不了。
//   根因：SpringBoard 侧意图捕获失效（intentHooks=18 但 SB INTENT 0 次），插件没有权威信号
//   判断用户点的是电池还是存储，靠「有无 %23」猜必然顾此失彼 —— DROP 保电池就牺牲存储。
//   本版回到最小干预：带 path 的页恢复原样放行（KEEP path target，v2.8.6 及以前的行为），
//   让系统自己完成跳转；仅保留 v2.8.7 真正有效的 SKIP duplicate realtime 去重。
//   代价：恢复 v2.8.6 的「点电池偶发跳存储」（41.log pid=91177），但保证常用目标都能打开。
//   参考：QuickPrefs 开源实现（github.com/yur1xpp/QuickPrefs）用 [[UIApplication _openURL:]]
//   打开 prefs:root=...&path=...，%23 来自系统对整串 URL 的百分号编码，非插件可依赖的稳定指纹。
//
// ===== v2.8.7：修「点电池跳到存储 / 同一目标跳两次」（41.log）=====
//   41.log 决定性证据：整份日志 SB INTENT 出现 0 次、AUTO_OPEN intent=NO launch=NO —— SpringBoard
//   侧外部意图捕获全程失效，插件只能靠 URL 形态判目标。真实快捷指令目标一律带 %23
//   （BATTERY_USAGE%23-85 / General%23-85&path=STORAGE_MGMT%23-85），恢复页一律不带 %23。
//   ① 点A跳B：pid=91177 裸 prefs: → AUTO_OPEN 后紧跟无 %23 的 prefs:root=General&path=STORAGE_MGMT
//      （状态恢复上一页），旧版 KEEP path target 无条件放行 → fire 存储，点电池却跳存储。
//      本版改为 DROP path replay（无 %23 且无 fresh intent 一律丢弃），耐心等真正 %23 目标。
//   ② 跳两次：pid=91003/91058 窗口内 DELAY fire 后，同一目标 3~7 秒后被再次投递并 REALTIME fire。
//      本版记录上次 fire 目标，8s 内同目标重复投递 SKIP duplicate realtime。
//   电池主页大写页兜底（无前置裸 prefs: 的 Prefs:root=BATTERY_USAGE）不在 AUTO_OPEN 分支，未受影响。
//
// ===== v2.8.6：彻底移除偏好面板 bundle / PreferenceLoader 入口（修 40.log 退出闪退）=====
//   40.log：v2.8.5 纯只读面板（无开关/无按钮/不写偏好/无 didSelect）加载后，
//   左滑返回退出时 Preferences 仍换 PID，且连 EXCEPTION 都抓不到 —— iOS 15 +
//   SettingsRevamp 下自定义 PSListController 面板的退出/销毁路径本身就是雷区，
//   改面板代码无解。本版按用户选择：不再编译/打包 QPSRCompatPrefs 面板与入口 plist，
//   设置里不再显示本插件页，从根上消除「打开插件→左滑退出」闪退。
//   使用说明移到 control 的 Description（Sileo 简介）。跳转逻辑（双进程注入、
//   PSURLManager processURL hook、%23 权威目标、电池主页放行、防粘页、0.35s fire）完全不变。
//
// ===== v2.8.5：面板改纯只读，插件默认常开（按用户选择彻底去掉开关）=====
//   39.log：v2.8.4 点开关已不崩（连点三次 nav toggle done 都写出、状态正确保存），
//   但退出设置时 Preferences 仍换 PID —— iOS 15 + SettingsRevamp 下只要 Preferences
//   发生偏好写入/交互，最终仍会在退出/重载路径触发 block-as-array 崩溃。
//   本版：偏好面板纯只读（无开关、无按钮、不写偏好、不实现 didSelect，cell 全关交互）；
//   Tweak 侧 QPEnabled 恒 YES（默认常开，停用请卸载插件）。跳转逻辑完全不变。
//
// ===== v2.8.4：导航栏按钮点击后只写偏好、不更新任何 UI（修 38.log 闪退）=====
//   38.log v2.8.3：`nav toggle -> OFF (sync=1)` 写出且新进程 enabled=NO，证明写入成功；
//   崩溃发生在写入之后的 UI 更新（改按钮标题 / 改 cell 文字触发 UIKit 重绘，
//   iOS 15 + SettingsRevamp 下 block-as-array）。本版点击只写偏好 + 打日志后立刻返回，
//   按钮标题固定「切换开关」，状态在下次进入页面时读取显示。跳转逻辑完全不变。
//
// ===== v2.8.3：偏好面板禁用 cell 选中，开关改到导航栏（修 37.log 点开关闪退）=====
//   37.log v2.8.2：面板 specifiers loaded / toggle row rendered 都写出，说明面板已加载并渲染；
//   但点击开关后连 didSelect 第一行都没写就换 PID —— 崩溃在 UIKit 的 cell 选中/取消选中
//   事件分发阶段（iOS 15 + SettingsRevamp 下 deselect 内部把 block 当数组访问）。
//   在 didSelect 里改逻辑无法躲开（根本进不到）。根治：cell userInteractionEnabled=NO、
//   不实现 didSelect；开关放 UINavigationItem.rightBarButtonItem，走导航栏事件通道。
//   跳转逻辑（电池主页放行、%23 权威目标、防粘页、0.35s fire）完全不变。
//
// ===== v2.8.2：偏好面板去掉 UISwitch，纯行点击切换 =====
//   36.log：v2.8.1 已写 PREFS custom switch attached，但点开关没有任何 custom toggle，
//   进程直接换新 PID —— UISwitch 自己的触控事件分发在 iOS 15 + SettingsRevamp 下崩溃。
//   Root.plist 仍是 PSStaticTextCell；面板不再挂 UISwitch，cell 显示
//   「启用兼容与诊断（已开启/已关闭）」，点这一行由 didSelect 直接读写偏好。
//   跳转逻辑完全不变。
//
// ===== v2.8.1：偏好面板不再使用 PSSwitchCell =====
//   35.log：点「启用兼容与诊断」仍会让 Preferences 闪退；iOS 15 + SettingsRevamp 下
//   PSSwitchCell / PSListController 的 cell 绑定与 didSelect 路径不稳定。Root.plist 改为
//   PSStaticTextCell，QPSRCompatListController 自己挂 UISwitch 并直接读写
//   com.netskao.qpsrcompat / Enabled。跳转逻辑（电池主页放行、%23 权威目标）完全不变。
//
// ===== v2.8.0：放行「电池主页」快捷指令（大写无 %23 的 Prefs:root=BATTERY_USAGE）=====
//   用户明确「我进的就是电池主页，这也进不了吗？」——34.log 裸 prefs: → 大写电池页被
//   v2.4 的 QPIsUpperBatteryReplay 无条件 DROP，连真正点电池主页也进不去。
//   33.log 已证明其他快捷指令全带小写 %23（权威目标会先锁定）。故改为：
//     · 窗口内无权威目标时，大写电池页当兜底目标放行（AUTO_OPEN + 核心判定块两处）；
//     · 窗口内已有权威 %23 目标时仍 DROP，防电池恢复页覆盖真实目标造成粘页。
//   新增 batteryHomepageFallback 标志串联 AUTO_OPEN KEEP 与核心判定（避免刚 KEEP 又被 DROP）。
//   推演 7 场景全过：电池主页可进、点 Tweaks/存储/电池子页 %23 不被粘、大写 Tweaks 仍拦。
//
// ===== v2.7.1：修偏好面板点任意处闪退（QPSRCompatListController didSelect）=====
//   34.log pid=88446：点「使用说明」分组(section=0 row=0) → super didSelect 内部抛
//   -[__NSMallocBlock__ objectAtIndex:]（iOS15 PSListController 对无 action 的分组/文字 cell
//   误把 block 当数组）。异常在 UIKit 深层，旧 @try/@catch 抓到但页面已损坏，点开关/返回/任意处皆闪退。
//   本面板无需父类导航，didSelect 一律不调 super，只 deselect，从根上避开。改动仅在偏好面板类。
//
// ===== v2.7.0：冷启 fire 延迟从 ~1.4s 缩到 0.35s =====
//   用户反馈「冷启动跳转延时太长」。根因：旧逻辑 wait = QP_STARTUP_WINDOW(1.5) - elapsed，
//   目标 t≈0.07 锁定后空等到窗口末尾才 fire。33.log 证明恢复噪音都在目标后 ≤1ms 注入完，
//   且有 SKIP/DROP 主动拦，无需等满窗口。新增 QP_FIRE_DELAY 0.35 固定短缓冲，
//   两处 fire（主 hold + fallback）都改用它；QP_STARTUP_WINDOW 1.5 不动（仍负责噪音判定）。
//   跳转逻辑（权威 %23 目标、大写页拦截、粘页防护）一律不动，纯延迟优化。
//
// ===== QPSRCompat-31.log 的回归（v2.6.0）=====
//   v2.5 拦掉「单独大写 Tweaks」后，粘页仍通过 pid=86966 的路径复现：
//     prefs: → AUTO_OPEN intent=NO → Prefs:root=Tweaks（无 %23）
//       → QPIsUpperSystemTarget KEEP（keptNow=YES）→ TARGET lock upper fallback → fire Tweaks。
//   v2.5 的 QPIsUpperTweaksReplay 拦截带 !keptNow 条件，而这条经 AUTO_OPEN KEEP 后
//   keptNow=YES，拦不到；它正是 27.log 当初要求放行的「裸 prefs: + 大写 Tweaks」形态。
//   决定性证据：29/30/31 三份日志中，真实快捷指令一律带小写 %23（电池/Tweaks/存储），
//   从无「只发大写页」的真实跳转；27.log 放行大写页的前提实测从未出现。
//   v2.6 修复：QPIsUpperNoHashTarget 统一判据 —— 冷启窗口内所有无 %23 大写 Prefs:root=<pane>
//   一律视为 Revamp 恢复噪音，在 AUTO_OPEN 分支与核心判定块两处都 DROP，不再逐页打补丁，
//   彻底根治「拦一个转移到下一个」的粘页闭环。带 %23 小写目标、path 目标全不动。
//   日志字面量 DROP upper no-hash replay 供构建校验确认新分支存在。
//
// ===== QPSRCompat-30.log 的回归（v2.5.0）=====
//   v2.4 拦掉大写电池恢复页后，粘页对象转移到 Tweaks：
//     pid=86740：冷启直接收到 Prefs:root=Tweaks（无 %23、无前置裸 prefs:）
//       → TARGET lock upper fallback → fire Tweaks → Tweaks 成恢复页 → 闭环。
//   其余点 Tweaks 的快捷指令全是小写 prefs:root=Tweaks%23-85（pid=86741/42/43/48），
//   带 %23 走 isQuick 权威分支，全部跳对；日志 DROP upper battery replay 证明 v2.4 拦截生效。
//   根因：大写 Tweaks 无标记，既可能是「裸 prefs:→插件页」真实目标（27.log，用户要求放行），
//   也可能是「单独恢复页」噪音（30.log）。区分点：前者在 AUTO_OPEN 被 KEEP（keptNow=YES）。
//   v2.5 修复：新增 QPIsUpperTweaksReplay 判据，在核心判定块 !keptNow 时 DROP 单独大写 Tweaks
//   （日志 DROP upper Tweaks replay），不影响 keptNow=YES 的 27.log 场景，也不影响小写 %23 目标。
//
// ===== QPSRCompat-29.log 的回归（v2.4.0）=====
//   现象：多次杀后台、反复跳转后，最后怎么都跳到电池页。
//   证据：v2.3 段所有带小写 %23 标记的快捷指令全部跳对——
//     pid=86440 点 Tweaks→rain的返回 → fire Tweaks ✅；pid=86442/43/45/47/50 点电池 → fire
//     BATTERY_USAGE ✅（后到的存储/Tweaks 恢复页均被 SKIP replay）。
//   唯一坏序列 pid=86449（粘页元凶）：
//     prefs: → SKIP_BARE → AUTO_OPEN intent=NO → Prefs:root=BATTERY_USAGE（无 %23）
//     → KEEP upper system target → TARGET lock upper fallback → fire 电池。
//   根因：大写无标记 Prefs:root=BATTERY_USAGE 是 Revamp 恢复的上一页，不是跳转目标。
//     一旦 fire 电池，电池页又成恢复页，形成闭环 → 「怎么跳都回电池」。
//     真实电池快捷指令一律小写 prefs:root=BATTERY_USAGE%23-N（带 %23），走 isQuick 权威分支。
//   v2.4 修复：新增 QPIsUpperBatteryReplay 判据（大写 Prefs: + root=BATTERY_USAGE + 无 %23），
//     在 AUTO_OPEN 分支与核心判定块两处 DROP 该恢复页（日志 DROP upper battery replay），
//     不 KEEP、不 fire；不影响小写 %23 电池目标，也不影响大写 Tweaks 放行。
//
// ===== QPSRCompat-28.log 的回归（v2.3.0）=====
//   v2.2 放行大写 Tweaks 后引入新回归：大写页被当成与小写 %23 同级的「真实目标」参与
//   「最后一条胜出」，1ms 后到达的 Revamp 恢复页会把真正的目标 supersede 掉：
//     pid=85843：小写 %23 存储 TARGET lock(seq=1) → 1ms 后大写 Prefs:root=Tweaks 也
//                TARGET lock(seq=2) → fire seq=2(Tweaks) → 点存储却跳到 Tweaks，存储作废。
//     pid=85840：小写 %23 Tweaks → 大写 Prefs:root=Tweaks seq=2 覆盖（同页无害，机制相同）。
//   根因：大写 Prefs:root=<pane> 既是「杀后台点快捷指令的真实目标」，也是「Revamp 状态恢复的
//   上一页」，两者 URL 完全同形，v2.2 让它们平级竞争，后到者胜出。
//   v2.3 修复：区分权威目标与兜底目标——
//     · 权威目标 = 小写 %23 标记 或 KEEP 的 path/大写页（本次真实跳转指纹），先到即锁定；
//     · 大写页降级为兜底目标：只有窗口内还没有任何权威目标时才算目标，一旦有权威目标在先，
//       后到的大写页一律 SKIP replay，绝不参与「最后一条胜出」。
//   推演验证：点存储/电池→不被大写 Tweaks 覆盖；杀后台点 Tweaks/电池→仍正常落到目标页。
//   日志字面量 TARGET lock upper fallback 供构建校验确认兜底分支存在。
//
// ===== QPSRCompat-27.log 的回归（v2.2.0）=====
//   杀后台后点快捷指令跳「Tweaks 插件页」仍卡一级菜单：
//     pid=85372/85377/85382/85385/85393/85394：
//       prefs: → AUTO_OPEN intent=NO → Prefs:root=Tweaks → DROP auto-replay → 停在一级菜单，
//       4~7s 后用户手动点进 Tweaks 才 PASSTHRU。
//   v2.1 的 QPIsUpperSystemTarget 明确排除 root=Tweaks（当时当成 Revamp 手动开设置的自动重放
//   噪音），结果把最常用的插件页目标一刀切 DROP。27.log 证明「裸 prefs: + 大写 Prefs:root=Tweaks」
//   在「杀后台点快捷指令」和「手动开设置自动重放」两条路径上完全相同，intent=NO /
//   delegateHooks=0/0 已无第三方信号可用，只能放行。
//   v2.2：QPIsUpperSystemTarget 不再排除 Tweaks —— 大写 Prefs:root=Tweaks 视为真实目标，
//   KEEP upper Tweaks target → DELAY hold/fire，杀后台后可直接落到插件页。
//   代价：手动开设置时若 Revamp 重放 Tweaks 也会跟随（通常只是恢复到上次所在页面，与 iOS
//   状态恢复一致）。构建校验 grep 日志字面量 KEEP upper Tweaks target 确认分支存在。
//
// ===== QPSRCompat-26.log 的回归（v2.1.0）=====
//   点电池快捷指令发的是【大写系统页】Prefs:root=BATTERY_USAGE（无 %23、无 path）：
//     pid=84331/84336/84341：prefs: → AUTO_OPEN → Prefs:root=BATTERY_USAGE → DROP → 卡一级/什么也不跳。
//   v1.9 把「小写 prefs: + %23 数字标记」设为唯一真实目标指纹后，大写系统页被一刀切当
//   恢复页 DROP —— 这正是「点电池什么也不跳 / 删设置后台后卡一级菜单」的回归根因。
//   但大写 Prefs:root=Tweaks 是手动开设置时的自动重放噪音（8.log~26.log 反复出现），必须继续 DROP。
//   两类都是大写 + 无 %23 + 无 path，只能按 root 值区分：
//     · root=Tweaks（Revamp 自动重放根页）→ DROP
//     · root=其他具体系统 pane（BATTERY_USAGE 等）→ 真实跳转目标，KEEP + 延迟放行。
//
// ===== QPSRCompat-25.log 的乱跳机制（v2.0.0）=====
//   pid=82575：prefs:root=Tweaks%23-85 窗口内 fire（跳 Tweaks，正确），
//             1ms~4s 后 prefs:root=General&path=STORAGE_MGMT（小写、无 %23，状态恢复页）
//             走窗口外宽松判据 QPIsRealExternalJump（小写+body 即可）被 REALTIME fire → 跳存储。
//   这就是「跳完目标页又被顶到别的页」的乱跳。根因有三：
//     ① 窗口外判据太松（小写+body 不算 %23 指纹）；② 抑制窗口仅 0.5s，够不到 4s；
//     ③ 窗口内 DELAY fire 不更新 QPLastRealJump，抑制逻辑从未激活。
//   v2.0：窗口外 REALTIME 与分支3抑制统一到 %23 指纹；窗口内 fire 也写时间戳；
//         抑制窗口延长到 6s，只拦「小写 prefs: 无 %23」恢复页，大写 Prefs: 用户点击照常放行。
//

// ===== QPSRCompat-23.log 暴露的两个失效机制（v1.8.0）=====
//   A. 窗口内：真实目标总被状态恢复页 supersede。
//      pid=82059 prefs:root=BATTERY_USAGE%23-85 (hold seq=1) → Prefs:root=Tweaks (hold seq=2)
//                → fire seq=2 Tweaks，真实目标被 superseded；
//      82067/82068/82070 同样：目标存储/Tweaks/电池，实际 fire 的却是另一页面。
//      只有恢复页恰好等于目标页时才看着成功 —— 这就是「有时候失效」。
//      大写 Prefs: 是 iOS 状态恢复的上一页，紧跟真实目标 1ms 到达。v1.8：窗口内一旦
//      捕获小写真实目标，大写恢复页直接 SKIP replay，不参与「最后一条胜出」。
//   B. 窗口外：dispatch_after 在频繁杀后台时根本不执行。
//      23.log 有 4 次 DELAY real hold，仅 1 次 fire；失败的三次后面紧跟新进程 CTOR
//      （进程活不到 0.45s block 到期，主队列 delay 没机会跑）。
//      v1.8：窗口外真实跳转改为同步立即放行（REALTIME fire），URL 立刻送出不依赖 runloop；
//      紧随的大写恢复页用 QPLastRealJump 时间戳在 0.5s 内抑制（SKIP replay-after-real）。
//   窗口内的 delay 保留（冷启那一刻进程稳定，Revamp 注入需要时间）。
//
// ===== QPSRCompat-22.log 的决定性证据（v1.7.0）=====
//   成功样本全部是「带 %23 数字标记的真实目标」在冷启窗口内 hold→fire：
//     pid=81776 prefs:root=Tweaks%23-85 (t=0.066) → DELAY hold/fire → 成功
//     pid=81779 BATTERY_USAGE%23-85 (t=0.064)    → DELAY hold/fire → 成功
//   失败样本全部是「同类真实目标」落在窗口外 → 走分支3 PASSTHRU 零延迟：
//     PASSTHRU t=3.628/4.515/7.381/36.570 state=2 prefs:root=Tweaks / BATTERY_USAGE
//   这些 URL 同样由 %23 剥离而来（REWRITE2 已执行），区别只在 elapsed>1.5s。
//   结论：真正决定成败的是「有没有延迟」，不是「是不是冷启动」。进程一旦存活超过
//   1.5 秒，后续每次外部跳转都被零延迟放行，Revamp 面板重组/状态恢复随即把它打回
//   一级菜单 —— 这就是「跳转一频繁就不行」。
//   v1.6.0 的启动参数取证已证伪：22.log 全部进程 delegateHooks=0/0，零 LAUNCH option，
//   setDelegate: 在 %ctor 时 UIApplication delegate 已设好且该类未实现该 hook 命中路径。
//   v1.7.0：改为按 URL 指纹判定真实跳转 —— 小写 `prefs:` + `%23` 数字标记（QuickPrefs
//   独有，大写 Prefs: 内部重放不带）一律「短延迟放行」：窗口内等到窗口末尾（沿用原逻辑）；
//   窗口外固定短延迟 0.45s。用独立的 QPRealSeq 序号保证连续跳转只放最后一次，杜绝
//   「点完又自己跳回旧页」。保留 v1.2 %23 剥离 / v1.1 存储 KEEP / DROP auto-replay /
//   裸 prefs: AUTO_OPEN / 前台零延迟等全部已验证行为。
//
// ===== QPSRCompat-21.log 的结论 =====
//   `URLHOOK UIApplication 7 / LSApplicationWorkspace 7`、`intentHooks=18`，但依旧没有
//   一条 `SB INTENT`：SpringBoard 侧这些 URL 方法一个都没被调用过，说明快捷跳转不是从
//   SpringBoard 的 UIKit/LaunchServices 发起的。继续在这条路上加 hook 没有意义。
//   `STACK` 已确认无 path 的 `Prefs:root=Tweaks` 来自 Preferences 内部通知；真正外部
//   跳转的权威信号应当在 **本进程的启动参数**：通过 URL scheme 冷启动时
//   `application:didFinishLaunchingWithOptions:` 的 launchOptions 带
//   `UIApplicationLaunchOptionsURLKey`，手动点图标启动则没有。
//   v1.6.0：Preferences 侧 hook `-[UIApplication setDelegate:]` 拿到真实 delegate，
//   再 hook 它的 `application:didFinishLaunchingWithOptions:` /
//   `application:openURL:options:`，记录启动 URL。冷启窗口内裸 prefs: 之后若存在
//   带 body 的启动 URL，就用它合成外部意图，走 v1.3 的 KEEP external / fallback 流程；
//   手动点图标没有启动 URL，仍 DROP 内部重放，不会自动跳 Tweaks。
//   同时修正 Preferences 侧 CTOR 的版本字符串（21.log 里仍打 v1.4.0，实为漏改字符串）。
//
// ===== QPSRCompat-20.log 的决定性证据 =====
//   URLMETHOD 列出了真实存在的 selector：
//     UIApplication: openURL:withCompletionHandler:、_openURL:originatingView:options:completionHandler:、
//                    _openURL:options:openApplicationEndpoint:completionHandler:、_applicationOpenURL:payload: …
//     LSApplicationWorkspace: openURL:withOptions:、openURL:withOptions:error:、
//                             openURL:configuration:completionHandler:、_sf_openURL:withOptions:completionHandler: …
//   v1.4.0 hook 的 `openURL:options:error:` / `openURL:options:completionHandler:` 在这两个类上
//   根本不存在（intentHooks=4 只多了一个 _openURL:），所以依旧零 SB INTENT。
//   STACK ambiguous-no-path 显示无 path 的 Prefs:root=Tweaks 是经 _CFXNotificationPost
//   在 Preferences 进程内部发出的 —— 它是状态恢复/自动重放，不是外部点击。真实快捷跳转的
//   指纹是 `prefs:root=Tweaks%23-85`（81231：hold → fire 成功），失败进程只有裸 prefs: +
//   内部通知。v1.5.0 不再猜：按 URLMETHOD 清单把 SpringBoard 侧所有可能的 URL 发起口全部
//   hook，确保外部 prefs: 意图一定能落进标记文件；无标记时继续 DROP 内部重放（避免手动开
//   设置自己跳），有标记时无 path 目标也放行。
//
// ===== QPSRCompat-19.log 暴露的 v1.3.0 盲区 =====
//   `CTOR ... intentHooks=3` 说明 3 个公开 openURL hook 都装上了，但整份日志没有一条
//   `SB INTENT`，所有 `INTENT load - fresh=NO`：QuickPrefs 从桌面/快捷菜单发起跳转走的
//   不是 -[UIApplication openURL:] / -[LSApplicationWorkspace openURL:]，与其私有 hook
//   惯例一致 —— 它用的是 -[UIApplication _openURL:]。因此标记永远为空，无 path 的
//   `Prefs:root=Tweaks` 仍被 DROP（80625/80630），这就是「冷启 Tweaks 跳不了，而带 path
//   的电池/存储照常能跳」。
//   v1.4.0：SpringBoard 侧补 hook -_openURL:、-_openURL:options:、LSApplicationWorkspace
//   -openURL:options:error: / -openURL:options:completionHandler:；并在 SB 启动时把
//   UIApplication / LSApplicationWorkspace 上所有含 URL 的 selector 打到日志（URLMETHOD），
//   用于确认真实入口。Preferences 侧对「裸 prefs: 后的无 path 目标」打调用栈（STACK），
//   若下版仍无 SB INTENT，就能靠栈直接定位真实发起者，不再猜。
//
// ===== 历史回顾 =====
//   v0.9.0：用 applicationState + 进程启动经过时长区分冷启点击与前台点击，冷启跳转可用。
//   v1.0.0：窗口 3s→1.5s；裸 prefs: 视为「手动打开设置」；前台点击递增 seq 取消旧 hold。
//   v1.1.0：裸 prefs: 后仅无 path 的 URL 才丢弃，带 &path= 的存储页保留（修复冷启跳存储误伤）。
//   v1.2.0：%23 剥离只删紧随的数字标记，保留 / 深层 path（修复插件子页跳不到）。
//
// ===== QPSRCompat-18.log 暴露的 v1.2.0 残留问题 =====
//   成功样本（有真实目标 URL，冷启进程中没有裸 prefs:）：
//     pid=80046  prefs:root=Tweaks&path=OpenSSH       → hold → fire
//     pid=80056  General%23-85&path=STORAGE_MGMT%23-85 + Prefs:root=BATTERY_USAGE → fire BATTERY_USAGE
//     pid=80058  BATTERY_USAGE%23-85 + Prefs:root=Tweaks                       → fire Tweaks
//   失败样本（冷启进程以裸 prefs: 开头，其后只有无 path 的 Prefs:root=Tweaks）：
//     pid=80059  prefs: → AUTO_OPEN → Prefs:root=Tweaks → DROP auto-replay → 停在一级设置菜单
//     pid=80060  同上，之后 state=0 的点击才 PASSTHRU 正常
//   也就是说：QuickPrefs 从桌面/快捷指令冷启跳「Tweaks 列表」时，Settings 进程收到的
//   序列与「手动点设置图标后 QuickPrefs 自动重放」完全相同 —— 都是裸 prefs: +
//   Prefs:root=Tweaks。v1.1 的一刀切 DROP 会把真实跳转一并丢掉，这就是「只能用一次、
//   第二次冷启动只到一级页」的直接原因。可见信号已不足以区分，必须从 SpringBoard 侧取证。
//
// ===== v1.3.0 方案：外部跳转意图标记 =====
//   1. SpringBoard 进程 hook -[UIApplication openURL:]、
//      -[UIApplication openURL:options:completionHandler:]、
//      -[LSApplicationWorkspace openURL:]，只记录 scheme 为 prefs/preferences 且
//      带 body 的 URL，写入 /var/mobile/Library/Caches/QPSRCompat.intent
//      （格式：CFAbsoluteTime|URL）。原样调用 orig，零干扰。
//   2. Preferences 进程在 %ctor 读取标记，仅当「记录时间早于本进程启动 ≤3s」才认作
//      本次冷启动的外部跳转意图。手动点设置图标不会产生这个标记，因此不会重演
//      「手动打开设置自己跳 Tweaks」。
//   3. 冷启动窗口内裸 prefs: 之后的无 path URL：
//        · 有有效外部意图 → KEEP external，按原逻辑 hold → fire；
//        · 无外部意图 → 维持 v1.1 的 DROP auto-replay。
//   4. 兜底：若标记存在但目标 URL 始终没送到 Preferences（只看到裸 prefs:），
//      在窗口末尾直接 fire 标记里的 URL（先做 %23 剥离）。QPStartupFired 防止重复跳。
//   5. 保留 v1.2 %23 剥离、前台零延迟 PASSTHRU、CANCEL stale hold 等全部行为。
//
// 开关：com.netskao.qpsrcompat / Enabled（默认开）。
// 日志：/var/mobile/Library/Caches/QPSRCompat.log
//   前缀：CTOR / TRACE / SB INTENT / INTENT load / AUTO_OPEN / KEEP external /
//         KEEP path target / DROP auto-replay / SKIP_BARE / DELAY hold/fire /
//         DELAY superseded / FIRE external fallback / FALLBACK skip / CANCEL stale hold /
//         PASSTHRU / REWRITE2。
// 适配：iPhone13 Pro Max / iOS 15.3.1 / 多巴胺 + RootHide(隐根) / ElleKit / arm64e / rootless

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <unistd.h>
#include <stdarg.h>
#include <substrate.h>

#define QP_PREFS_BUNDLE  @"com.apple.Preferences"
#define QP_SB_BUNDLE     @"com.apple.springboard"
#define QP_DEFAULTS      @"com.netskao.qpsrcompat"
#define QP_KEY_ENABLED   @"Enabled"
#define QP_STARTUP_WINDOW 1.5
// v2.7.0：fire 延迟与冷启判定窗口解耦。旧逻辑 wait = QP_STARTUP_WINDOW - elapsed，
//        目标在 t≈0.07 锁定后要空等到 1.5s 窗口末尾才 fire（用户体感等待 ~1.4s）。
//        33.log 证明恢复噪音都在目标后 ≤1ms 注入完，且有 SKIP/DROP 主动拦，
//        无需等满窗口。固定 0.35s 短缓冲即可，只判定窗口不变（仍负责噪音识别）。
#define QP_FIRE_DELAY    0.35
#define QP_INTENT_PATH   @"/var/mobile/Library/Caches/QPSRCompat.intent"

static BOOL QPIsPrefs = NO;
static CFAbsoluteTime QPProcStart = 0;
static IMP QPOrigProcessURL = NULL;
static unsigned long QPStartupSeq = 0;   // 冷启动窗口内递增序号：只放最后一条 / 用于取消旧 hold
static unsigned long QPRealSeq = 0;      // v1.7 窗口外真实跳转序号：连续跳转只放最后一次
static BOOL QPWindowHasRealTarget = NO;  // v1.8 冷启窗口内已捕获小写 prefs 真实目标
static CFAbsoluteTime QPLastRealJump = 0;// v2.0 上次真实跳转(窗口内 fire 或窗口外 REALTIME)放行的时间
#define QP_REPLAY_SUPPRESS  6.0           // v2.0 真实跳转后抑制状态恢复页的秒数（覆盖 25.log 的 t=4.084）
static BOOL QPAutoOpen = NO;             // 冷启动窗口内出现过裸 prefs: → 可能是手动打开设置
static BOOL QPStartupFired = NO;         // 本次冷启动窗口是否已经真正 fire 过目标（兜底去重）
static NSString *QPLastFiredTarget = nil;// v2.8.7 上次真正 fire 的目标（%23 已剥离），用于抑制窗口外重复重放

static IMP QPOrigSBOpenURL = NULL;
static IMP QPOrigSBOpenURLOptions = NULL;
static IMP QPOrigWSOpenURL = NULL;
static IMP QPOrigSBPrivateOpenURL = NULL;
static IMP QPOrigSBPrivateOpenURLOptions = NULL;
static IMP QPOrigWSURLOptionsError = NULL;
static IMP QPOrigWSURLOptionsCompletion = NULL;
static NSURL *QPExternalIntentURL = nil;
static CFAbsoluteTime QPExternalIntentTime = 0;
static BOOL QPLaunchedByURL = NO;
static NSURL *QPLaunchURL = nil;
static IMP QPOrigSetDelegate = NULL;
static IMP QPOrigDidFinish = NULL;
static IMP QPOrigOpenURLOptions = NULL;

@interface PSURLManager : NSObject
+ (instancetype)sharedManager;
- (void)processURL:(NSURL *)url animated:(BOOL)animated fromSearch:(BOOL)fromSearch withCompletion:(id)completion;
@end

// ---------------- 日志 ----------------
static NSArray *QPLogPaths(void) {
    return @[@"/var/mobile/Library/Caches/QPSRCompat.log",
             @"/var/mobile/Media/QPSRCompat.log",
             @"/tmp/QPSRCompat.log",
             @"/var/jb/var/mobile/Library/Caches/QPSRCompat.log"];
}

static void QPLog(NSString *text) {
    @autoreleasepool {
        NSString *line = [text stringByAppendingString:@"\n"];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *path in QPLogPaths()) {
            @try {
                NSFileManager *fm = [NSFileManager defaultManager];
                if (![fm fileExistsAtPath:path]) {
                    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                  withIntermediateDirectories:YES attributes:nil error:NULL];
                    [fm createFileAtPath:path contents:nil attributes:nil];
                }
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (fh) {
                    [fh seekToEndOfFile];
                    [fh writeData:data];
                    [fh closeFile];
                }
            } @catch (NSException *e) { }
        }
    }
}

// ---------------- 开关 ----------------
// v2.8.5：面板已改为纯只读，不再提供开关；插件默认常开。
// 恒返回 YES，忽略任何历史残留的 Enabled=NO（用户测试期可能写过），
// 确保覆盖安装后跳转兼容立即生效；如需停用请卸载本插件。
static BOOL QPEnabled(void) {
    return YES;
}

// 裸 prefs:（scheme 后无 body）判定 —— 手动打开设置 / 系统冷启动噪音
static BOOL QPIsBarePrefsURL(NSURL *url) {
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString];
    NSUInteger idx = [scheme length] + 1;  // scheme + ':'
    NSString *body = abs.length > idx ? [abs substringFromIndex:idx] : @"";
    return [body length] == 0;
}

// 删除 URL 里每个 %23 及其【紧随的数字标记】（数字可带前导 '-'）。
// 只删到第一个非数字字符为止，遇到 '/' 或 '&' 立即停止，保留后续 path 层级。
// v1.7：真实外部跳转指纹 —— 小写 `prefs:` scheme 且带 body。
// QuickPrefs 拼出的跳转一律是小写 prefs:root=...；系统/设置内部重放是大写 Prefs:root=...。
// 22.log 全部成功样本是小写+带 %23 标记，全部 DROP 样本是大写 Prefs:，大小写即分界线。
static BOOL QPIsRealExternalJump(NSURL *url) {
    if (!url) return NO;
    NSString *scheme = [url scheme] ?: @"";
    // 必须是小写 prefs: / preferences:（大小写敏感，排除大写 Prefs: 内部重放）
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    return abs.length > ([scheme length] + 1);   // scheme: 之后还有 body
}

// v1.9.0：QuickPrefs 真实跳转目标的【唯一权威指纹】。
// 只有小写 prefs: + body 里带 %23 数字标记（QuickPrefs 拼 URL 时的 #N 后缀）才算本次目标。
// 24.log pid=82295 决定性证据：真实目标 prefs:root=BATTERY_USAGE%23-85 先 hold(seq=1)，
// 1ms 后状态恢复的上一页 prefs:root=General&path=STORAGE_MGMT（小写、无 %23）也 hold(seq=2)
// 并成为「最后一条」，fire 存储、把电池 supersede 掉 → 跳错页。这就是反复「有时失效」的根因。
// 判据从「大小写」收紧为「%23 数字标记」，一切无标记 URL（大写 Prefs: 恢复页、
// 小写无 %23 的上一页）都不再参与竞争，一次收敛。
static BOOL QPIsQuickPrefsTarget(NSURL *url) {
    if (!QPIsRealExternalJump(url)) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    NSRange r = [abs rangeOfString:@"%23"];
    if (r.location == NSNotFound) return NO;
    NSUInteger i = r.location + 3;             // 跳过 "%23"
    NSUInteger len = [abs length];
    if (i < len && [abs characterAtIndex:i] == '-') i++;  // 可选负号（%23-85）
    if (i >= len) return NO;
    unichar c = [abs characterAtIndex:i];
    return (c >= '0' && c <= '9');             // %23 后必须紧跟数字标记
}

// v2.2.0：大写 Prefs:root=<具体 pane> 是真实跳转目标（电池 BATTERY_USAGE / 插件页 Tweaks 等），
// 不是自动重放噪音。v1.9 只认小写 %23 指纹，把这类大写页一刀切 DROP，导致「点电池什么也不跳 /
// 卡一级菜单」；v2.1 放行系统页但仍把 Tweaks 当噪音 DROP，27.log 证明杀后台跳 Tweaks 同样卡一级。
// 现只要带具体 root 值（大写 Prefs: 或 Preferences:）一律视为真实目标放行：
//   · root=BATTERY_USAGE  —— 电池快捷指令目标
//   · root=Tweaks         —— 插件页快捷指令目标（v2.2 起放行）
//   · root=General&path=… —— 存储等带 path 的目标（本就由 path 分支 KEEP）
// 仅裸大写 Prefs:（无 root= body）仍不匹配，保持 SKIP_BARE 处理。
static BOOL QPIsUpperSystemTarget(NSURL *url) {
    if (!url) return NO;
    NSString *scheme = [url scheme] ?: @"";
    // 只处理大写 Prefs: / Preferences:（小写 prefs: 走 QPIsQuickPrefsTarget）
    if (![scheme isEqualToString:@"Prefs"] && ![scheme isEqualToString:@"Preferences"]) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    NSUInteger idx = [scheme length] + 1;      // scheme + ':'
    if (abs.length <= idx) return NO;
    NSString *body = [abs substringFromIndex:idx];
    NSString *prefix = @"root=";
    if (![body hasPrefix:prefix]) return NO;
    NSString *root = [body substringFromIndex:[prefix length]];
    NSRange amp = [root rangeOfString:@"&"];
    if (amp.location != NSNotFound) root = [root substringToIndex:amp.location];
    if (root.length == 0) return NO;
    return YES;
}

// v2.2.0：区分日志字面量 —— 大写 Tweaks 放行单独打 KEEP upper Tweaks target，
// 便于构建校验和日志直接确认该分支生效（其余系统页仍是 KEEP upper system target）。
static BOOL QPIsUpperTweaks(NSURL *url) {
    if (!QPIsUpperSystemTarget(url)) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    NSRange r = [abs rangeOfString:@"root=Tweaks" options:NSCaseInsensitiveSearch];
    return r.location != NSNotFound;
}

// v2.4.0：大写 Prefs:root=BATTERY_USAGE 是「粘页」恢复噪音，不是本次跳转目标。
// 决定性证据（29.log）：真实电池快捷指令一律是小写 prefs:root=BATTERY_USAGE%23-85/%2317，
//   带 %23 数字标记，走 isQuick 权威分支、全部跳对；而无标记的大写 Prefs:root=BATTERY_USAGE
//   只在「裸 prefs: → AUTO_OPEN intent=NO」的杀后台冷启序列里出现（pid=86449），
//   是 Revamp 恢复的上一页。它在窗口内被 KEEP 成目标 → fire 电池 → 电池页又成恢复页，
//   形成「怎么跳都回到电池」的粘页闭环。
// 判据：大写 Prefs: + root=BATTERY_USAGE + 无 %23 数字标记。word-boundary 限制 root 值，
//   不误伤 root=BATTERY_USAGEXXX 之类；path 分支（存储）在别处处理，不受影响。
static BOOL QPIsUpperBatteryReplay(NSURL *url) {
    if (!QPIsUpperSystemTarget(url)) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    // 带 %23 数字标记的是真实 QuickPrefs 目标（虽然理论上是小写，这里仍保守排除）
    if ([abs rangeOfString:@"%23"].location != NSNotFound) return NO;
    NSRange r = [abs rangeOfString:@"root=BATTERY_USAGE" options:NSCaseInsensitiveSearch];
    if (r.location == NSNotFound) return NO;
    NSUInteger end = r.location + @"root=BATTERY_USAGE".length;
    if (end < [abs length]) {
        unichar c = [abs characterAtIndex:end];
        // 只允许 & 或字符串结尾，防止 root=BATTERY_USAGE2 之类误匹配
        if (c != '&') return NO;
    }
    return YES;
}

// v2.5.0：单独出现的大写 Prefs:root=Tweaks（无 %23）是 Revamp 恢复的插件页，粘页元凶。
// 决定性证据（30.log）：v2.4 拦掉大写电池页后，粘页转移到 Tweaks——
//   pid=86740 冷启动直接收到 Prefs:root=Tweaks（无 %23、无前置裸 prefs:），
//   走「兜底目标」→ fire Tweaks → Tweaks 又成恢复页，形成新闭环。
//   其余点 Tweaks 的快捷指令一律小写 prefs:root=Tweaks%23-85（pid=86741/42/43/48），带 %23。
// 与 27.log「裸 prefs: → 大写 Tweaks」的区别：那条在 AUTO_OPEN 分支被 KEEP（keptNow=YES），
//   是用户要求的真实目标；本判据只在 !keptNow（无前置裸 prefs:）时由调用处拦截，两者不冲突。
static BOOL QPIsUpperTweaksReplay(NSURL *url) {
    if (!QPIsUpperTweaks(url)) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    if ([abs rangeOfString:@"%23"].location != NSNotFound) return NO;
    return YES;
}

// v2.6.0：统一判据 —— 冷启动窗口内，所有无 %23 的大写 Prefs:root=<pane> 都是 Revamp
//   恢复的上一页，不是真实跳转目标。决定性证据（29/30/31 三份日志）：
//     · 真实快捷指令一律带小写 %23（电池 / Tweaks / 存储），三份日志无一次例外；
//     · 31.log pid=86966：裸 prefs: → 大写 Prefs:root=Tweaks（无 %23）经 AUTO_OPEN
//       的 QPIsUpperSystemTarget KEEP → fire Tweaks，是仅剩的粘页路径。
//     27.log 当初放行大写页的前提（快捷指令只发大写、无 %23）在实测中从未出现。
//   本判据把电池 / Tweaks / 其他系统页统一识别为恢复噪音，AUTO_OPEN 与核心判定块
//   两处一律 DROP，不再逐页打补丁，避免「拦一个又转移到下一个」。
static BOOL QPIsUpperNoHashTarget(NSURL *url) {
    if (!QPIsUpperSystemTarget(url)) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    if ([abs rangeOfString:@"%23"].location != NSNotFound) return NO;
    return YES;
}

static NSURL *QPStripHashSuffix(NSURL *url) {
    NSString *abs = [url absoluteString];
    if (!abs) return nil;
    NSMutableString *m = [abs mutableCopy];
    BOOL changed = NO;
    while (true) {
        NSRange r = [m rangeOfString:@"%23"];
        if (r.location == NSNotFound) break;
        NSUInteger i = r.location + 3;          // 跳过 "%23"
        NSUInteger len = [m length];
        if (i < len && [m characterAtIndex:i] == '-') i++;  // 可选负号（如 %23-85）
        while (i < len) {                        // 仅吞掉连续数字，遇到 '/' '&' 等即停
            unichar c = [m characterAtIndex:i];
            if (c >= '0' && c <= '9') i++;
            else break;
        }
        [m deleteCharactersInRange:NSMakeRange(r.location, i - r.location)];
        changed = YES;
    }
    if (!changed || [m length] == 0) return nil;
    return [NSURL URLWithString:m];
}

// ---------------- SpringBoard 侧：记录外部 prefs: 跳转意图（只写文件，原样放行）----------------
static BOOL QPIsPrefsWithBody(NSURL *url) {
    if (!url) return NO;
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"prefs"] && ![scheme isEqualToString:@"preferences"]) return NO;
    NSString *abs = [url absoluteString] ?: @"";
    return abs.length > ([scheme length] + 1);
}

static void QPSBRecordIntent(NSURL *url) {
    @autoreleasepool {
        if (!QPIsPrefsWithBody(url)) return;
        NSString *abs = [url absoluteString] ?: @"";
        NSString *line = [NSString stringWithFormat:@"%.6f|%@", CFAbsoluteTimeGetCurrent(), abs];
        @try {
            [line writeToFile:QP_INTENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        } @catch (NSException *e) { }
        QPLog([NSString stringWithFormat:@"SB INTENT %@", abs]);
    }
}

static BOOL QPHookSBOpenURL(id self, SEL _cmd, NSURL *url) {
    QPSBRecordIntent(url);
    if (QPOrigSBOpenURL) {
        return ((BOOL (*)(id, SEL, NSURL *))QPOrigSBOpenURL)(self, _cmd, url);
    }
    return NO;
}

static BOOL QPHookSBOpenURLOptions(id self, SEL _cmd, NSURL *url, NSDictionary *options, id completion) {
    QPSBRecordIntent(url);
    if (QPOrigSBOpenURLOptions) {
        return ((BOOL (*)(id, SEL, NSURL *, NSDictionary *, id))QPOrigSBOpenURLOptions)(
            self, _cmd, url, options, completion);
    }
    return NO;
}

static BOOL QPHookWSOpenURL(id self, SEL _cmd, NSURL *url) {
    QPSBRecordIntent(url);
    if (QPOrigWSOpenURL) {
        return ((BOOL (*)(id, SEL, NSURL *))QPOrigWSOpenURL)(self, _cmd, url);
    }
    return NO;
}

// QuickPrefs 惯例：私有 -_openURL: 才是它真正用的发起口（19.log 证明公开 openURL: 拦不到）
static BOOL QPHookSBPrivateOpenURL(id self, SEL _cmd, NSURL *url) {
    QPSBRecordIntent(url);
    if (QPOrigSBPrivateOpenURL) {
        return ((BOOL (*)(id, SEL, NSURL *))QPOrigSBPrivateOpenURL)(self, _cmd, url);
    }
    return NO;
}

static BOOL QPHookSBPrivateOpenURLOptions(id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    QPSBRecordIntent(url);
    if (QPOrigSBPrivateOpenURLOptions) {
        return ((BOOL (*)(id, SEL, NSURL *, NSDictionary *))QPOrigSBPrivateOpenURLOptions)(
            self, _cmd, url, options);
    }
    return NO;
}

static BOOL QPHookWSURLOptionsError(id self, SEL _cmd, NSURL *url, NSDictionary *options, void *error) {
    QPSBRecordIntent(url);
    if (QPOrigWSURLOptionsError) {
        return ((BOOL (*)(id, SEL, NSURL *, NSDictionary *, void *))QPOrigWSURLOptionsError)(
            self, _cmd, url, options, error);
    }
    return NO;
}

static BOOL QPHookWSURLOptionsCompletion(id self, SEL _cmd, NSURL *url, NSDictionary *options, id completion) {
    QPSBRecordIntent(url);
    if (QPOrigWSURLOptionsCompletion) {
        return ((BOOL (*)(id, SEL, NSURL *, NSDictionary *, id))QPOrigWSURLOptionsCompletion)(
            self, _cmd, url, options, completion);
    }
    return NO;
}

// 按 20.log 的 URLMETHOD 清单，把 SpringBoard 侧所有可能的 URL 发起口全部 hook。
// 这些 selector 的第一个对象参数都是 NSURL *，其余都是对象/指针，用 id 传 ABI 安全。
typedef struct {
    Class cls;
    SEL sel;
    IMP orig;
    int argc;   // 除 self/_cmd/url 之后的对象参数个数
} QPURLHook;

// 每个类一份 orig IMP，避免同名 selector 在两个类上共用 hook 槽导致 orig 串味
static QPURLHook QPURLHooks[48];
static NSUInteger QPURLHookCount = 0;

static QPURLHook *QPFindURLHook(id self, SEL sel) {
    Class c = object_getClass(self);
    for (NSUInteger i = 0; i < QPURLHookCount; i++) {
        if (QPURLHooks[i].sel != sel) continue;
        Class t = c;
        while (t) {
            if (t == QPURLHooks[i].cls) return &QPURLHooks[i];
            t = class_getSuperclass(t);
        }
    }
    return NULL;
}

static BOOL QPHookGenericURL(id self, SEL _cmd, NSURL *url, ...) {
    QPSBRecordIntent(url);
    QPURLHook *h = QPFindURLHook(self, _cmd);
    if (!h || !h->orig) return NO;
    va_list ap;
    va_start(ap, url);
    BOOL ret = NO;
    switch (h->argc) {
        case 0: {
            va_end(ap);
            ret = ((BOOL (*)(id, SEL, NSURL *))h->orig)(self, _cmd, url);
            break;
        }
        case 1: {
            id a1 = va_arg(ap, id); va_end(ap);
            ret = ((BOOL (*)(id, SEL, NSURL *, id))h->orig)(self, _cmd, url, a1);
            break;
        }
        case 2: {
            id a1 = va_arg(ap, id); id a2 = va_arg(ap, id); va_end(ap);
            ret = ((BOOL (*)(id, SEL, NSURL *, id, id))h->orig)(self, _cmd, url, a1, a2);
            break;
        }
        case 3: {
            id a1 = va_arg(ap, id); id a2 = va_arg(ap, id); id a3 = va_arg(ap, id); va_end(ap);
            ret = ((BOOL (*)(id, SEL, NSURL *, id, id, id))h->orig)(self, _cmd, url, a1, a2, a3);
            break;
        }
        default:
            va_end(ap);
            return NO;
    }
    return ret;
}

static int QPInstallURLHooks(Class cls, NSString *label) {
    // SEL 在本工具链不是编译期常量，必须在函数体内赋值
    static SEL sels[14];
    static int argcList[] = { 1, 3, 3, 2, 1, 1, 0, 1, 2, 2, 2, 3, 1, 2 };
    static BOOL selsReady = NO;
    if (!selsReady) {
        sels[0]  = @selector(openURL:withCompletionHandler:);
        sels[1]  = @selector(_openURL:options:openApplicationEndpoint:completionHandler:);
        sels[2]  = @selector(_openURL:originatingView:options:completionHandler:);
        sels[3]  = @selector(_openURL:originatingView:completionHandler:);
        sels[4]  = @selector(_applicationOpenURL:payload:);
        sels[5]  = @selector(_px_navigateToURL:completionHandler:);
        sels[6]  = @selector(applicationOpenURL:);
        sels[7]  = @selector(openURL:withOptions:);
        sels[8]  = @selector(openURL:withOptions:error:);
        sels[9]  = @selector(openURL:configuration:completionHandler:);
        sels[10] = @selector(_sf_openURL:withOptions:completionHandler:);
        sels[11] = @selector(_sf_openURL:inApplication:withOptions:completionHandler:);
        sels[12] = @selector(openSensitiveURL:withOptions:);
        sels[13] = @selector(openSensitiveURL:withOptions:error:);
        selsReady = YES;
    }
    int n = 0;
    if (!cls) return 0;
    for (NSUInteger i = 0; i < sizeof(sels) / sizeof(sels[0]); i++) {
        if (class_getInstanceMethod(cls, sels[i]) && QPURLHookCount < 48) {
            QPURLHook *h = &QPURLHooks[QPURLHookCount++];
            h->cls = cls;
            h->sel = sels[i];
            h->orig = NULL;
            h->argc = argcList[i];
            MSHookMessageEx(cls, sels[i], (IMP)QPHookGenericURL, &h->orig);
            n++;
        }
    }
    QPLog([NSString stringWithFormat:@"URLHOOK %@ %d", label, n]);
    return n;
}

// 把类上所有含 URL 的 selector 打出来，确认真实发起口（只在 SpringBoard 启动时一次）
static void QPLogURLSelectors(Class cls, NSString *label) {
    if (!cls) return;
    @autoreleasepool {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(cls, &n);
        if (!ms) return;
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int i = 0; i < n && [names count] < 40; i++) {
            NSString *nm = NSStringFromSelector(method_getName(ms[i]));
            if (nm && [[nm lowercaseString] rangeOfString:@"url"].location != NSNotFound) {
                [names addObject:nm];
            }
        }
        free(ms);
        QPLog([NSString stringWithFormat:@"URLMETHOD %@ %@", label,
               [names count] ? [names componentsJoinedByString:@","] : @"-"]);
    }
}

// ---------------- Preferences 侧：读取/消费外部跳转意图 ----------------
static void QPLoadIntent(void) {
    @autoreleasepool {
        @try {
            NSString *s = [NSString stringWithContentsOfFile:QP_INTENT_PATH
                                                    encoding:NSUTF8StringEncoding error:NULL];
            NSArray *parts = [s componentsSeparatedByString:@"|"];
            if ([parts count] >= 2) {
                CFAbsoluteTime t = [[parts objectAtIndex:0] doubleValue];
                NSString *urlStr = [[parts subarrayWithRange:NSMakeRange(1, [parts count] - 1)]
                                    componentsJoinedByString:@"|"];
                NSURL *u = [NSURL URLWithString:urlStr];
                // 只认「本进程启动前 3s 内」由 SpringBoard 记录的意图；
                // 手动点设置图标不会产生它，避免重演 v1.0 的自动跳 Tweaks。
                if (u && t >= QPProcStart - 3.0 && t <= QPProcStart + 0.15) {
                    QPExternalIntentURL = [u copy];
                    QPExternalIntentTime = t;
                }
            }
        } @catch (NSException *e) { }
        QPLog([NSString stringWithFormat:@"INTENT load %@ fresh=%@",
               QPExternalIntentURL ? [QPExternalIntentURL absoluteString] : @"-",
               QPExternalIntentURL ? @"YES" : @"NO"]);
    }
}

static BOOL QPHasFreshIntent(void) {
    if (!QPExternalIntentURL) return NO;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    return (now - QPExternalIntentTime) <= 3.0;
}

static void QPConsumeIntent(void) {
    QPExternalIntentURL = nil;
    @try {
        [@"" writeToFile:QP_INTENT_PATH atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } @catch (NSException *e) { }
}

// 对「裸 prefs: 后的无 path 目标」打调用栈：若 SpringBoard 侧仍抓不到意图，
// 栈里会直接指出是谁在调 processURL:，下一版即可精确 hook，不再靠猜。
static void QPLogStack(NSString *tag) {
    @autoreleasepool {
        NSArray *syms = [NSThread callStackSymbols];
        NSUInteger total = [syms count];
        NSUInteger max = total < 12 ? total : 12;
        for (NSUInteger i = 2; i < max; i++) {
            QPLog([NSString stringWithFormat:@"STACK %@ [%lu] %@", tag,
                   (unsigned long)i, [syms objectAtIndex:i]]);
        }
    }
}

// ---------------- Preferences 侧：从启动参数取「外部 URL 冷启动」权威信号 ----------------
static BOOL QPHookDidFinish(id self, SEL _cmd, id app, NSDictionary *options);
static BOOL QPHookOpenURLOptions(id self, SEL _cmd, id app, NSURL *url, NSDictionary *options);

static void QPInstallDelegateHooks(id delegate) {
    if (!delegate) return;
    @autoreleasepool {
        Class dc = object_getClass(delegate);
        SEL sd = @selector(application:didFinishLaunchingWithOptions:);
        if (!QPOrigDidFinish && class_getInstanceMethod(dc, sd)) {
            MSHookMessageEx(dc, sd, (IMP)QPHookDidFinish, (IMP *)&QPOrigDidFinish);
        }
        SEL so = @selector(application:openURL:options:);
        if (!QPOrigOpenURLOptions && class_getInstanceMethod(dc, so)) {
            MSHookMessageEx(dc, so, (IMP)QPHookOpenURLOptions, (IMP *)&QPOrigOpenURLOptions);
        }
    }
}

static void QPHookSetDelegate(id self, SEL _cmd, id delegate) {
    @try { QPInstallDelegateHooks(delegate); } @catch (NSException *e) { }
    if (QPOrigSetDelegate) {
        ((void (*)(id, SEL, id))QPOrigSetDelegate)(self, _cmd, delegate);
    }
}

static BOOL QPHookDidFinish(id self, SEL _cmd, id app, NSDictionary *options) {
    @try {
        NSURL *u = [options objectForKey:UIApplicationLaunchOptionsURLKey];
        if (u && QPIsPrefsWithBody(u)) {
            QPLaunchedByURL = YES;
            QPLaunchURL = [u copy];
            QPLog([NSString stringWithFormat:@"LAUNCH option %@", [u absoluteString] ?: @"-"]);
        }
    } @catch (NSException *e) { }
    if (QPOrigDidFinish) {
        return ((BOOL (*)(id, SEL, id, NSDictionary *))QPOrigDidFinish)(self, _cmd, app, options);
    }
    return YES;
}

static BOOL QPHookOpenURLOptions(id self, SEL _cmd, id app, NSURL *url, NSDictionary *options) {
    @try {
        CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - QPProcStart;
        if (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW && QPIsPrefsWithBody(url)) {
            QPLaunchedByURL = YES;
            QPLaunchURL = [url copy];
            QPLog([NSString stringWithFormat:@"LAUNCH openURL t=%.3f %@", elapsed, [url absoluteString] ?: @"-"]);
        }
    } @catch (NSException *e) { }
    if (QPOrigOpenURLOptions) {
        return ((BOOL (*)(id, SEL, id, NSURL *, NSDictionary *))QPOrigOpenURLOptions)(
            self, _cmd, app, url, options);
    }
    return NO;
}

// 冷启动窗口内：若从 launchOptions / 早期 openURL 拿到带 body 的 URL，合成外部意图
static void QPAdoptLaunchIntent(void) {
    if (QPExternalIntentURL || !QPLaunchedByURL || !QPLaunchURL) return;
    if (!QPIsPrefsWithBody(QPLaunchURL)) return;
    QPExternalIntentURL = [QPLaunchURL copy];
    QPExternalIntentTime = QPProcStart;
    QPLog([NSString stringWithFormat:@"ADOPT launch intent %@", [QPLaunchURL absoluteString] ?: @"-"]);
}

// ---------------- Hook（MSHookMessageEx：保留原始 IMP 以便延迟调用）----------------
static void QPHookedProcessURL(id self, SEL _cmd, NSURL *url, BOOL animated, BOOL fromSearch, id completion) {
    @autoreleasepool {
        if (!url) {
            if (QPOrigProcessURL) ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, url, animated, fromSearch, completion);
            return;
        }
        CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - QPProcStart;
        UIApplicationState appState = [[UIApplication sharedApplication] applicationState];
        NSString *stateStr = (appState == UIApplicationStateActive) ? @"0" :
                             (appState == UIApplicationStateInactive) ? @"1" : @"2";
        BOOL inStartup = (elapsed >= 0 && elapsed < QP_STARTUP_WINDOW);
        NSURL *use = url;   // 默认原样；块内可能被 %23 剥离替换

        if (QPIsPrefs && QPEnabled()) {
            QPLog([NSString stringWithFormat:@"TRACE t=%.3f state=%@ url=%@ anim=%@ search=%@ comp=%@",
                   elapsed, stateStr, [url absoluteString] ?: @"-",
                   animated ? @"Y" : @"N", fromSearch ? @"Y" : @"N",
                   completion ? @"Y" : @"N"]);

            // 1. 裸 prefs: 处理
            if (QPIsBarePrefsURL(url)) {
                QPLog([NSString stringWithFormat:@"SKIP_BARE t=%.3f %@", elapsed, [url absoluteString] ?: @"-"]);
                if (inStartup) {
                    QPAdoptLaunchIntent();
                    BOOL freshIntent = QPHasFreshIntent();
                    QPAutoOpen = YES;
                    QPLog([NSString stringWithFormat:@"AUTO_OPEN t=%.3f intent=%@ launch=%@",
                           elapsed, freshIntent ? @"YES" : @"NO", QPLaunchedByURL ? @"YES" : @"NO"]);
                    if (freshIntent) {
                        // 外部跳转：不要取消更早的目标 hold；并在窗口末尾准备兜底 fire。
                        if (QPStartupSeq == 0 && !QPStartupFired) {
                            NSURL *intent = [QPExternalIntentURL copy];
                            NSURL *clean = QPStripHashSuffix(intent) ?: intent;
                            if (clean) {
                                unsigned long mySeq = ++QPStartupSeq;
                                double wait = QP_FIRE_DELAY;   // v2.7：固定短缓冲
                                QPLog([NSString stringWithFormat:@"DELAY fallback hold seq=%lu wait=%.2f %@",
                                       mySeq, wait, [clean absoluteString] ?: @"-"]);
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                                               dispatch_get_main_queue(), ^{
                                    @autoreleasepool {
                                        if (mySeq != QPStartupSeq) {
                                            QPLog([NSString stringWithFormat:@"FALLBACK superseded seq=%lu", mySeq]);
                                            return;
                                        }
                                        if (QPStartupFired) {
                                            QPLog([NSString stringWithFormat:@"FALLBACK skip (target already fired) seq=%lu", mySeq]);
                                            return;
                                        }
                                        QPStartupFired = YES;
                                        QPLog([NSString stringWithFormat:@"FIRE external fallback %@",
                                               [clean absoluteString] ?: @"-"]);
                                        QPConsumeIntent();
                                        if (QPOrigProcessURL) {
                                            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                                                self, _cmd, clean, NO, NO, nil);
                                        }
                                    }
                                });
                            }
                        }
                    } else {
                        if (QPStartupSeq > 0) {
                            QPLog([NSString stringWithFormat:@"CANCEL stale hold seq=%lu", QPStartupSeq]);
                            QPStartupSeq++;
                        }
                    }
                }
                return;
            }

            NSURL *fixed = QPStripHashSuffix(url);
            if (fixed) {
                use = fixed;
                QPLog([NSString stringWithFormat:@"REWRITE2 %@ -> %@",
                       [url absoluteString] ?: @"-", [use absoluteString] ?: @"-"]);
            }

            // 2. 冷启动窗口 + 非前台
            if (inStartup && appState != UIApplicationStateActive) {
                // v2.3：本条是否在 AUTO_OPEN 分支里刚被 KEEP 为目标（供下方放行它本身）
                BOOL keptNow = NO;
                // v2.8：本条是「电池主页」快捷指令目标（大写无 %23），窗口内无权威目标时兜底放行
                BOOL batteryHomepageFallback = NO;
                if (QPAutoOpen) {
                    // 裸 prefs: 后的 URL：带 path 的是明确子页目标，放行；
                    // 无 path 的顶层页：有外部意图标记才是真实跳转，否则是自动重放，丢弃。
                    NSString *absStr = [use absoluteString] ?: @"";
                    BOOL hasPath = ([absStr rangeOfString:@"path=" options:NSCaseInsensitiveSearch].location != NSNotFound);
                    if (!hasPath) {
                        if (QPHasFreshIntent()) {
                            QPLog([NSString stringWithFormat:@"KEEP external t=%.3f %@ intent=%@",
                                   elapsed, absStr,
                                   QPExternalIntentURL ? [QPExternalIntentURL absoluteString] : @"-"]);
                            QPConsumeIntent();
                        } else if (QPIsUpperBatteryReplay(url)) {
                            // v2.8.0：电池主页本身是合法目标。用户明确「我进的就是电池主页」，
                            // 34.log 里裸 prefs: → 大写电池页被无条件 DROP，导致点电池快捷指令
                            // 进不去。改为：窗口内还没有权威目标时，把大写电池页当兜底目标放行；
                            // 已有权威 %23 目标时仍 DROP（防恢复页覆盖真实目标造成粘页）。
                            // 33.log 已证明其他快捷指令全带 %23，会先锁定，故此放行不会误伤。
                            if (!QPWindowHasRealTarget) {
                                QPWindowHasRealTarget = YES;
                                keptNow = YES;
                                batteryHomepageFallback = YES;
                                QPLog([NSString stringWithFormat:@"KEEP battery homepage t=%.3f %@ (fallback)",
                                       elapsed, absStr]);
                            } else {
                                QPLog([NSString stringWithFormat:@"DROP upper battery replay t=%.3f %@ (real target kept)",
                                       elapsed, absStr]);
                                QPLogStack(@"upper-battery-replay");
                                return;
                            }
                        } else if (QPIsUpperNoHashTarget(url)) {
                            // v2.6.0：裸 prefs: 后紧跟的无 %23 大写页（31.log pid=86966 的大写 Tweaks）
                            // 是 Revamp 恢复的上一页，不是真实跳转目标。真实快捷指令一律带小写 %23，
                            // 走 isQuick 权威分支，不受影响。一律 DROP，不再 KEEP/fire，彻底断粘页。
                            QPLog([NSString stringWithFormat:@"DROP upper no-hash replay t=%.3f %@",
                                   elapsed, absStr]);
                            QPLogStack(@"upper-no-hash-replay");
                            if (!QPWindowHasRealTarget) QPStartupSeq++;
                            return;
                        } else if (QPIsUpperSystemTarget(url)) {
                            // 带 %23 的大写系统页（实测未出现，保守放行）：快捷指令真实目标。
                            if (QPIsUpperTweaks(url)) {
                                QPLog([NSString stringWithFormat:@"KEEP upper Tweaks target t=%.3f %@",
                                       elapsed, absStr]);
                            } else {
                                QPLog([NSString stringWithFormat:@"KEEP upper system target t=%.3f %@",
                                       elapsed, absStr]);
                            }
                            QPWindowHasRealTarget = YES;
                            keptNow = YES;   // v2.3：本条大写目标刚被 KEEP，下方不得当恢复页 SKIP
                        } else {
                            QPLog([NSString stringWithFormat:@"DROP auto-replay t=%.3f %@", elapsed, absStr]);
                            QPLogStack(@"ambiguous-no-path");
                            // v2.1：若已锁定真实目标（如大写电池页），自动重放噪音不得作废它的 hold
                            if (!QPWindowHasRealTarget) QPStartupSeq++;
                            return;
                        }
                    } else {
                        // v2.8.8：回退 v2.8.7 的 DROP。42.log 证实一刀切丢弃带 path 的页会误伤
                        // 「点存储打不开」：pid=91313 带 %23 目标正常打开；pid=91309/91314/91315
                        // 的 %23 目标根本没送达 Preferences，只有系统恢复的无标记存储页，v2.8.7
                        // 把它 DROP 后进程直接没了下文（91309 拖到 6.273s 才 PASSTHRU）。
                        // 用户装本插件前，电池/存储本就能正常跳（QuickPrefs 用私有 _openURL: 打开
                        // prefs:root=...&path=...，系统原生即可处理），只有 Tweaks 总页/下一级跳不了。
                        // 结论：对带 path 的页做最小干预——照原样当作目标放行，让系统完成跳转；
                        // 只保留真正有效的 SKIP duplicate realtime 去重。
                        QPLog([NSString stringWithFormat:@"KEEP path target t=%.3f %@", elapsed, absStr]);
                        if (QPHasFreshIntent()) QPConsumeIntent();
                        keptNow = YES;
                    }
                }
                // v1.9.0：恢复页噪音统一拦截。真实目标的唯一指纹是「小写 prefs: + %23 数字标记」。
                //       一旦窗口内锁定了真实目标，后续任何无标记 URL 都不能参与「最后一条胜出」：
                //         · 大写 Prefs:root=XXX —— iOS 状态恢复上一页（23.log）
                //         · 小写 prefs:root=XXX&path=... 无 %23 —— 状态恢复的带 path 上一页
                //           （24.log pid=82295：存储页把 BATTERY_USAGE%23-85 目标 supersede 掉）
                //       无真实目标时仍照原逻辑 hold/fire（保留手动打开设置后的恢复行为）。
                // v2.1：大写系统目标页（Prefs:root=BATTERY_USAGE 等）也算真实目标，
                // 不能落入下面的 SKIP replay 分支把自己丢掉。
                // v2.3.0：区分「权威真实目标」与「大写兜底目标」，修复 28.log 点存储跳 Tweaks：
                //   · 权威目标 = 小写 prefs: + %23 标记，或刚才 KEEP 的 path/大写页（keptNow）。
                //   · 大写 Prefs:root=<pane>（电池/Tweaks）降级为兜底：只有窗口内尚未锁定任何
                //     真实目标时才算目标；一旦权威目标在先，后到的大写页就是 Revamp 恢复噪音，
                //     必须 SKIP，绝不参与「最后一条胜出」。
                //   28.log pid=85843：小写 %23 存储先 lock(seq=1)，1ms 后大写 Prefs:root=Tweaks
                //   也 lock(seq=2) 并 fire → 跳到 Tweaks，存储被 superseded。本修复让后者走 SKIP。
                BOOL isQuick = QPIsQuickPrefsTarget(url);
                BOOL isUpper = QPIsUpperSystemTarget(url) && !isQuick;
                if (isQuick) {
                    // 权威目标：小写 %23 标记
                    QPWindowHasRealTarget = YES;
                    QPLog([NSString stringWithFormat:@"TARGET lock t=%.3f %@ (has %%23 marker)",
                           elapsed, [url absoluteString] ?: @"-"]);
                } else if (QPIsUpperBatteryReplay(url) && !QPWindowHasRealTarget) {
                    // v2.8.0：单独出现的大写电池页（无前置裸 prefs:）——电池主页快捷指令目标。
                    // 窗口内无权威目标时当兜底目标放行；有权威目标时落入下面的 SKIP replay。
                    QPWindowHasRealTarget = YES;
                    batteryHomepageFallback = YES;
                    QPLog([NSString stringWithFormat:@"TARGET lock battery homepage t=%.3f %@",
                           elapsed, [url absoluteString] ?: @"-"]);
                } else if (QPIsUpperNoHashTarget(url) && !batteryHomepageFallback) {
                    // v2.6.0：单独出现（无前置裸 prefs:）的无 %23 大写页是 Revamp 恢复噪音，
                    // 走下面兜底会 fire 并造成粘页，统一 DROP。按页面分日志字面量便于验证。
                    // v2.8：电池主页已在 AUTO_OPEN / 上方分支 KEEP（batteryHomepageFallback=YES），
                    //       必须跳过本 DROP 才能走到 fire；同时这里继续拦 Tweaks / 其他页。
                    if (QPIsUpperTweaksReplay(url)) {
                        QPLog([NSString stringWithFormat:@"DROP upper Tweaks replay t=%.3f %@ (no-bare)",
                               elapsed, [url absoluteString] ?: @"-"]);
                        QPLogStack(@"upper-tweaks-replay");
                    } else if (QPIsUpperBatteryReplay(url)) {
                        QPLog([NSString stringWithFormat:@"DROP upper battery replay t=%.3f %@ (no-bare)",
                               elapsed, [url absoluteString] ?: @"-"]);
                        QPLogStack(@"upper-battery-replay");
                    } else {
                        QPLog([NSString stringWithFormat:@"DROP upper no-hash replay t=%.3f %@ (no-bare)",
                               elapsed, [url absoluteString] ?: @"-"]);
                        QPLogStack(@"upper-no-hash-replay");
                    }
                    if (!QPWindowHasRealTarget) QPStartupSeq++;
                    return;
                } else if (keptNow || batteryHomepageFallback || (isUpper && !QPWindowHasRealTarget)) {
                    // 权威 KEEP（path/大写页）或兜底大写页：窗口内尚无真实目标时的跳转目标
                    QPWindowHasRealTarget = YES;
                    QPLog([NSString stringWithFormat:@"TARGET lock upper fallback t=%.3f %@",
                           elapsed, [url absoluteString] ?: @"-"]);
                } else if (QPWindowHasRealTarget) {
                    QPLog([NSString stringWithFormat:@"SKIP replay t=%.3f %@ (real target kept)",
                           elapsed, [url absoluteString] ?: @"-"]);
                    return;
                }

                // 真正的点击跳转：Revamp 尚未注入完成，延迟到窗口末尾；多条只放最后一条
                unsigned long mySeq = ++QPStartupSeq;
                NSURL *held = [use copy];
                id heldCompletion = [completion copy];
                BOOL heldAnim = animated, heldSearch = fromSearch;
                double wait = QP_FIRE_DELAY;   // v2.7：固定短缓冲，不再空等 1.5s 窗口末尾
                QPLog([NSString stringWithFormat:@"DELAY hold seq=%lu t=%.3f wait=%.2f %@", mySeq, elapsed, wait, [held absoluteString] ?: @"-"]);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        if (mySeq != QPStartupSeq) {
                            QPLog([NSString stringWithFormat:@"DELAY superseded seq=%lu %@", mySeq, [held absoluteString] ?: @"-"]);
                            return;
                        }
                        QPStartupFired = YES;
                        // v2.0：窗口内 fire 后同样记录时间，供分支3/2b 抑制紧随的状态恢复页
                        //       （25.log 82575：fire Tweaks 后 t=4.084 的存储恢复页必须被拦）。
                        QPLastRealJump = CFAbsoluteTimeGetCurrent();
                        // v2.8.7：记录本次真正 fire 的目标，供窗口外 REALTIME 去重（41.log 同一目标 fire 两次）
                        QPLastFiredTarget = [[held absoluteString] copy] ?: nil;
                        QPLog([NSString stringWithFormat:@"DELAY fire seq=%lu %@", mySeq, [held absoluteString] ?: @"-"]);
                        if (QPOrigProcessURL) {
                            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                                self, _cmd, held, heldAnim, heldSearch, heldCompletion);
                        }
                    }
                });
                return;
            }

            // 2b. v1.8：窗口外的「真实外部跳转」（小写 prefs: + body）同步立即放行。
            //     v1.7 用 dispatch_after 0.45s，但 23.log 显示 4 次 hold 只 fire 1 次 ——
            //     其余三次后面紧跟新进程 CTOR（1764→1766、1814→1816、1915→1917），
            //     即用户频繁杀后台时进程活不到 block 执行，主队列 delay 根本没机会跑。
            //     改为同步调用 orig，URL 立刻送出，不再依赖 runloop；紧随其后的大写
            //     状态恢复页由 QPLastRealJump 时间戳在分支3抑制，防止覆盖目标页。
            // v2.0：判据收紧为 QPIsQuickPrefsTarget —— 窗口外也必须是带 %23 数字标记的
            //       真实 QuickPrefs 跳转才 REALTIME fire。25.log t=4.084 的无 %23
            //       prefs:root=General&path=STORAGE_MGMT 是状态恢复页，旧版宽松判据
            //       （小写+body 即可）把它当真实跳转 fire，造成「跳完 Tweaks 又跳存储」。
            if (!inStartup && QPIsQuickPrefsTarget(url)) {
                // v2.8.7：抑制同一目标的重复 fire。41.log pid=91003/91058 里窗口内已
                // DELAY fire 过的目标，3~7 秒后被 QuickPrefs 再次投递，旧版又 REALTIME fire
                // 一次造成「跳过去又跳回来」。剥离 %23 后字符串相同且距上次 fire < 8s 即丢弃。
                NSString *useStr = [use absoluteString] ?: @"";
                if (QPLastFiredTarget && [useStr isEqualToString:QPLastFiredTarget] &&
                    QPLastRealJump > 0 &&
                    (CFAbsoluteTimeGetCurrent() - QPLastRealJump) < 8.0) {
                    QPLog([NSString stringWithFormat:@"SKIP duplicate realtime t=%.3f %@",
                           elapsed, useStr]);
                    return;
                }
                if (QPStartupSeq > 0) {
                    QPLog([NSString stringWithFormat:@"CANCEL stale hold seq=%lu", QPStartupSeq]);
                    QPStartupSeq++;
                    QPRealSeq++;
                }
                QPLastRealJump = CFAbsoluteTimeGetCurrent();
                QPLastFiredTarget = [useStr copy];
                QPRealSeq++;
                QPLog([NSString stringWithFormat:@"REALTIME fire seq=%lu t=%.3f %@",
                       QPRealSeq, elapsed, useStr]);
                if (QPOrigProcessURL) {
                    ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(
                        self, _cmd, use, animated, fromSearch, completion);
                }
                return;
            }

            // 3. 前台 / 进程稳定 → 立即放行，零延迟
            // v2.0：真实跳转（窗口内 fire 或窗口外 REALTIME）后 6s 内的「小写 prefs: 无 %23」
            //       是 iOS 状态恢复页（25.log 82575 t=4.084 的 prefs:root=General&path=STORAGE_MGMT），
            //       直接跳过，杜绝「跳完目标页又被恢复页顶到别处」的乱跳。
            //       只拦小写无 %23 —— 大写 Prefs: 是用户前台主动点击（1954/1960 的 PASSTHRU），
            //       必须照常放行，否则用户点了没反应。窗口内恢复页已由分支2的 SKIP replay 处理。
            if (QPIsRealExternalJump(url) && !QPIsQuickPrefsTarget(url) &&
                QPLastRealJump > 0 &&
                (CFAbsoluteTimeGetCurrent() - QPLastRealJump) < QP_REPLAY_SUPPRESS) {
                QPLog([NSString stringWithFormat:@"SKIP replay-after-real t=%.3f %@",
                       elapsed, [url absoluteString] ?: @"-"]);
                return;
            }
            //    有未 fire 的 hold 时递增 seq 让它 superseded，杜绝「点完后又自己跳」
            if (QPStartupSeq > 0) {
                QPLog([NSString stringWithFormat:@"CANCEL stale hold seq=%lu", QPStartupSeq]);
                QPStartupSeq++;
            }
            // v1.7：前台点击同样作废窗口外尚未 fire 的真实跳转 hold，
            //       否则 0.45s 后旧目标会把用户刚点的页面顶掉。
            if (QPRealSeq > 0) {
                QPLog([NSString stringWithFormat:@"CANCEL stale real seq=%lu", QPRealSeq]);
                QPRealSeq++;
            }
            QPLog([NSString stringWithFormat:@"PASSTHRU t=%.3f state=%@ %@", elapsed, stateStr, [use absoluteString] ?: @"-"]);
        }

        // 走到这里：前台零延迟放行（use 已含 %23 剥离）/ 开关关闭 / 非 Preferences 进程（use==url）
        if (QPOrigProcessURL) {
            ((void (*)(id, SEL, NSURL *, BOOL, BOOL, id))QPOrigProcessURL)(self, _cmd, use, animated, fromSearch, completion);
        }
    }
}

%ctor {
    @autoreleasepool {
        QPProcStart = CFAbsoluteTimeGetCurrent();
        QPStartupSeq = 0;
        QPRealSeq = 0;
        QPWindowHasRealTarget = NO;
        QPLastRealJump = 0;
        QPAutoOpen = NO;
        QPStartupFired = NO;
        QPLastFiredTarget = nil;   // v2.8.7
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"-";
        QPIsPrefs = [bid isEqualToString:QP_PREFS_BUNDLE];
        if (QPIsPrefs) {
            Class pm = objc_getClass("PSURLManager");
            if (pm) {
                SEL sel = @selector(processURL:animated:fromSearch:withCompletion:);
                if (class_getInstanceMethod(pm, sel)) {
                    MSHookMessageEx(pm, sel, (IMP)QPHookedProcessURL, (IMP *)&QPOrigProcessURL);
                }
            }
            QPLoadIntent();
            // 通过 setDelegate: 抓真实 AppDelegate，记录 didFinishLaunching 的 URL 启动参数
            Class appCls = objc_getClass("UIApplication");
            if (appCls) {
                SEL sd = @selector(setDelegate:);
                if (class_getInstanceMethod(appCls, sd)) {
                    MSHookMessageEx(appCls, sd, (IMP)QPHookSetDelegate, (IMP *)&QPOrigSetDelegate);
                }
            }
            @try {
                id existing = [[UIApplication sharedApplication] delegate];
                if (existing) QPInstallDelegateHooks(existing);
            } @catch (NSException *e) { }
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v2.8.8 state-based pid=%d bundle=%@ enabled=%@ orig=%@ delegateHooks=%d/%d",
                   getpid(), bid, QPEnabled() ? @"YES" : @"NO", QPOrigProcessURL ? @"YES" : @"NO",
                   QPOrigDidFinish ? 1 : 0, QPOrigOpenURLOptions ? 1 : 0]);
        } else {
            // SpringBoard：只记录外部 prefs: 意图，不改跳转行为
            int hooks = 0;
            Class app = objc_getClass("UIApplication");
            if (app) {
                SEL s1 = @selector(openURL:);
                if (class_getInstanceMethod(app, s1)) {
                    MSHookMessageEx(app, s1, (IMP)QPHookSBOpenURL, (IMP *)&QPOrigSBOpenURL);
                    hooks++;
                }
                SEL s2 = @selector(openURL:options:completionHandler:);
                if (class_getInstanceMethod(app, s2)) {
                    MSHookMessageEx(app, s2, (IMP)QPHookSBOpenURLOptions, (IMP *)&QPOrigSBOpenURLOptions);
                    hooks++;
                }
                // QuickPrefs 实际走私有 _openURL:（19.log 证明公开 openURL: 零命中）
                SEL s4 = @selector(_openURL:);
                if (class_getInstanceMethod(app, s4)) {
                    MSHookMessageEx(app, s4, (IMP)QPHookSBPrivateOpenURL, (IMP *)&QPOrigSBPrivateOpenURL);
                    hooks++;
                }
                SEL s5 = @selector(_openURL:options:);
                if (class_getInstanceMethod(app, s5)) {
                    MSHookMessageEx(app, s5, (IMP)QPHookSBPrivateOpenURLOptions, (IMP *)&QPOrigSBPrivateOpenURLOptions);
                    hooks++;
                }
            }
            Class ws = objc_getClass("LSApplicationWorkspace");
            if (ws) {
                SEL s3 = @selector(openURL:);
                if (class_getInstanceMethod(ws, s3)) {
                    MSHookMessageEx(ws, s3, (IMP)QPHookWSOpenURL, (IMP *)&QPOrigWSOpenURL);
                    hooks++;
                }
                SEL s6 = @selector(openURL:options:error:);
                if (class_getInstanceMethod(ws, s6)) {
                    MSHookMessageEx(ws, s6, (IMP)QPHookWSURLOptionsError, (IMP *)&QPOrigWSURLOptionsError);
                    hooks++;
                }
                SEL s7 = @selector(openURL:options:completionHandler:);
                if (class_getInstanceMethod(ws, s7)) {
                    MSHookMessageEx(ws, s7, (IMP)QPHookWSURLOptionsCompletion, (IMP *)&QPOrigWSURLOptionsCompletion);
                    hooks++;
                }
            }
            QPLogURLSelectors(app, @"UIApplication");
            QPLogURLSelectors(ws, @"LSApplicationWorkspace");
            hooks += QPInstallURLHooks(app, @"UIApplication");
            hooks += QPInstallURLHooks(ws, @"LSApplicationWorkspace");
            QPLog([NSString stringWithFormat:@"CTOR QPSRCompat v2.8.8 pid=%d bundle=%@ role=SB intentHooks=%d",
                   getpid(), bid, hooks]);
        }
    }
}
