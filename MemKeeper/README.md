# MemKeeper 后台保活（0.1.0）

iPhone 13 Pro Max / iOS 15.3.1 / RootHide（rootless）实验插件：让更多 App 留在后台不被系统清理。

> 仅完成静态 / CI 校验，真机行为需要装机确认（见文末「真机验证清单」）。

## 三个部件

| 部件 | 位置 | 作用 |
| --- | --- | --- |
| SpringBoard 插件 `MemKeeper.dylib` | `/var/jb/Library/MobileSubstrate/DynamicLibraries/` | 读偏好、枚举 App 进程 pid、每 3 秒写一份配置快照（4 个候选目录）、刷新已安装 App 列表 |
| root 守护进程 `memkeeperd` | `/var/jb/usr/bin/memkeeperd`（LaunchDaemon：`/var/jb/Library/LaunchDaemons/com.15set.memkeeperd.plist`） | 每 2 秒读最新配置快照，调用 `memorystatus_control` 调 jetsam 优先级 / 清理阈值，写状态与日志 |
| 设置界面 `MemKeeperPrefs.bundle` | `/var/jb/Library/PreferenceBundles/`（入口 `/var/jb/Library/PreferenceLoader/Preferences/MemKeeperPrefs.plist`） | 开关、App 多选列表（带搜索）、保护强度、清理阈值、运行状态、日志 |

## 原理（对应 XNU xnu-8020 / iOS 15）

1. **后台进程 jetsam 优先级**：iOS 后台 App 默认在 `JETSAM_PRIORITY_BACKGROUND = 3`；`FOREGROUND = 10`，`HOME(SpringBoard) = 16`，`IMPORTANT = 18`。jetsam 清理时按档位从低到高挑（`kern_memorystatus.c` 里 `for (band = 0; band < max; band++)`）。守护进程用 `memorystatus_control(MEMORYSTATUS_CMD_SET_PRIORITY_PROPERTIES, pid, 0, {priority}, sizeof)` 把被保护 App 的后台档位从 3 提到 8（UI_SUPPORT）或 9（FOREGROUND_SUPPORT）——仍低于前台 10。
   - 只在当前档位 < 目标档且 < 10（前台）时抬高，不碰前台 App。
   - 关闭开关 / 取消勾选 / 卸载时，把曾被抬高的进程放回 3。
2. **内存清理阈值**：`kern.memorystatus_available_pages_critical_base`（可写 sysctl）。内核默认 = 4% 物理内存（>3GB 机型；6GB ≈ 235MB），再加上 idle offset、上限为压力阈值 15%。把它设成 3% / 2% / 1% 会在下次压力评估时降低「开始清理」的水位；关闭/守护进程退出时恢复原值。
3. **守护进程自保**：rootless launchd 给守护进程的 jetsam 上限很低（社区实测约 6MB），启动时先 `MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT(自己, 0)` 移除上限（需要 `com.apple.private.memorystatus` entitlement，已签名进二进制）。

## RootHide 兼容设计

RootHide 下 root 守护进程访问 `/var/mobile` 可能失败（同类项目实测），所以配置/状态/日志都不依赖单一路径：
- 配置快照：SpringBoard 插件写 4 份 → `/var/mobile/Library/Preferences/`、`/var/tmp/`、`/var/jb/var/tmp/`、`/var/jb/tmp/`；守护进程取最新一份。快照超过 20 秒未更新视为失效（插件被卸载/崩溃时自动停用）。
- 如果快照一份都读不到，守护进程会退而直接读 `com.15set.memkeeper.plist` 里的标量设置（此时无法拿到 pid 列表，只生效清理阈值）。
- 状态 / 日志：守护进程写 4 份，设置界面取最新一份显示。

## 设置项（偏好域 `com.15set.memkeeper`）

- `enabled`（默认 NO）总开关
- `allApps`（默认 NO）保护所有非系统 App
- `protectApps`（NSArray，bundle id）自选保护列表
- `strongBand`（默认 YES）YES=档位 9 / NO=档位 8
- `criticalPercent`：0=系统默认 4%，3/2/1=放宽到 3%/2%/1%

## 调试

- 设置页「运行状态」实时显示：守护进程连接状态、配置来源路径、目标/已生效数量、critical_base 原值/当前值/默认值/生效值、vm_pressure_level、可用内存。
- 「查看日志」合并显示 `com.15set.memkeeper.daemon.log` 与 `com.15set.memkeeper.tweak.log`。
- 终端诊断（NewTerm，root）：
  ```
  cat /var/mobile/Library/Preferences/com.15set.memkeeper.status.plist
  sysctl kern.memorystatus_available_pages_critical_base kern.memorystatus_available_pages_critical kern.memorystatus_available_pages_pressure kern.memorystatus_vm_pressure_level
  ```

## 真机验证清单

1. 安装 → 注销 SpringBoard → 打开设置 → MemKeeper → 「运行状态」应显示「守护进程：已连接 v0.1.0」，配置来源路径非 `none`。
2. 打开总开关，勾 2～3 个 App，回桌面依次打开再切到后台。日志应出现 `boost <App>(pid N) 3 -> 9`。
3. 逐个开 4 个 App 后切回第 1 个：观察是否还重载。
4. 修改清理阈值到 2%：状态里 `critModified=1`、`critOrig` 应为原值；关掉后恢复。
5. 卸载（prerm）：确认 `sysctl kern.memorystatus_available_pages_critical_base` 回到原值。

## 已知限制

- 只影响「后台 App 被杀」与「清理水位」；单个 App 自身内存上限（per-process-limit）与 App 自己分配的内存放不下（物理内存硬上限）不在此版本范围。
- 后台 App 被抬到 9 后，如果 App 再次进前台，SpringBoard 会把档位设回 10，切回后台时由守护进程在 2 秒内重新抬高（存在 ≤2 秒窗口）。
- 注销 SpringBoard 后插件会重新加载并重写配置；守护进程不随注销重启。
- 卸载后曾被抬高的后台 App 会保持 9 直到它下一次切后台 / 重启设备（守护进程卸载时会尽力放回 3）。
