# 电池周期（BatteryCycleTime）King 修改版

记录「上次拔掉充电器之后」的亮屏 / 熄屏时长。

**本版核心改动：删掉「首次使用必须充到 100%」限制。装好 / 重置后直接开始计时，不用等充满。充电依然冻结本轮，拔线继续跑。**

## 保留的原有规则

- 插上充电器 → 本轮冻结并保留数值；拔电 → 开新一轮继续计时
- 亮屏 / 熄屏分开累加
- 每 5 秒采样屏幕亮灭；设置页每秒刷新并按最近采样外推（秒表效果）
- 停机空档 > 10 分钟不补，单次最多补 1 小时
- 保留完整日志：文件路径、状态标记、充电 / 拔电事件
- 状态文件缺失 / 损坏 / 字段不全自动初始化；运行期被删 30 秒内重建，不死锁
- 手动重置（Darwin 通知或 `.reset_request` 文件）

插件名：**电池周期**　作者：**King**　架构：**iphoneos-arm64e**（roothide，iOS 15+）

---

## ⚠️ 关于白苹果 / 闪退（务必先读）

之前的版本是在已编译的 dylib 上做机器码补丁，签名失效 → 闪退 / 白苹果。**那条路已彻底废弃。**

本项目**从 `Tweak.xm` 源码重新编译**，dylib 由 Theos 现场编译并用 `ldid` 正确签名，不会再有签名失效问题。设置面板沿用原版二进制（纯 UI，已验证不闪退），原样打包。

### 白苹果了怎么救

1. 强制重启：快速按音量+ → 快速按音量- → 长按侧边电源键到苹果 logo。
2. 出现苹果 logo 时**按住音量+不放**，进**安全模式**（插件不加载）。
3. 进桌面后 Sileo → 已安装 → 卸载「电池周期」→ 重启，即可正常进系统。

---

## 为什么必须云端编译

本机是 Windows，没有 Apple clang / iOS SDK。**arm64e 的 ABI v2 只有 Apple 下游 clang 能产出**，Linux/Windows 编出来的是 v1，会被 iOS 15 直接拒绝加载。所以只能用 **GitHub Actions 的 macOS runner**（`macos-15-intel`）编译。

`.github/workflows/build.yml` 已在作者的 `ios_tweak` 仓库用同款配置成功编译过，直接可用。

## 编译步骤（GitHub Actions）

1. 在 github.com **新建一个空仓库**（比如 `battery-cycle`，建议 Public，Actions 分钟数不限）。
2. 把本目录全部文件（含隐藏的 `.github/`）放到本地文件夹，例如 `C:\Users\Administrator\Documents\battery-cycle`。
3. 在该目录执行（PowerShell）：
   ```powershell
   cd C:\Users\Administrator\Documents\battery-cycle
   git init
   git add .
   git commit -m "battery cycle King: source build"
   git branch -M main
   git remote add origin https://github.com/<你的用户名>/battery-cycle.git
   git push -u origin main
   ```
   > push 偶发连接重置就直接重试。无任何代理。
4. 打开仓库 **Actions** 页 → 选 `build-battery-cycle` 最新运行 → 底部 **Artifacts** 下载 `battery-cycle-roothide`，解压得到 `.deb`。
   - 也可从 `artifacts-battery` 分支匿名下载：`https://github.com/<你的用户名>/battery-cycle/raw/artifacts-battery/<deb文件名>`

## 如果你有 Mac

装好 Xcode 命令行工具 + theos 后，在本目录直接：
```bash
export THEOS=~/theos
./build.sh
```
产物在 `packages/*.deb`。

## 安装 / 重启

```bash
dpkg -i com.netskao.batterycycletime_0.2.4_iphoneos-arm64e.deb
sbreload    # 或 killall -9 SpringBoard
```

## 看日志

```bash
tail -f /var/mobile/Library/Preferences/BatteryCycleTime/BatteryCycleTime.log
```

关键事件：`event=state_init`、`event=cycle_start`、`event=cycle_end`、`event=plugged`、`event=unplugged`、`event=engine_start`。装好后未插电应立刻出现 `cycle_start`——这就是「不用等充满」生效的证据。

## 手动重置

```bash
touch /var/mobile/Library/Preferences/BatteryCycleTime/.reset_request
# 或
notifyutil -p com.netskao.batterycycletime.reset
```
重置后：没插电 → 立刻开新一轮；插着电 → 先冻结，拔线后开新一轮。

## Sileo 源

`debs/` + `Packages`(含 SHA256/MD5) + `Packages.gz` + `Packages.xz` + `Release` 可直接静态托管；Sileo 添加源地址即可。若已有源含多个包，需把本包追加进索引后重新生成，不要直接覆盖。
