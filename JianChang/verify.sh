#!/bin/bash
# 工程静态实证自检（本机可跑，不依赖 Theos，不依赖 create_project.sh 历史模板）
# 用法: bash verify.sh            # 仅源码自检
#       bash verify.sh <out目录>  # 源码自检 + 产物 Mach-O 实证（out 为 CI artifact 解包目录）
set -e
cd "$(dirname "$0")"
PY="${PYTHON:-python3}"
command -v "$PY" >/dev/null 2>&1 || PY=python
OUTDIR="${1:-}"

"$PY" - "$OUTDIR" <<'PY'
import os, plistlib, re, struct, sys

root = os.getcwd()
outdir = sys.argv[1] if len(sys.argv) > 1 else ""
def fail(msg):
    print("FAIL:", msg); sys.exit(1)
def read(rel):
    return open(os.path.join(root, rel), encoding="utf-8").read()

# 1) 当前分支文件清单（D0138 + 隔离豆包/微信/抖音模块）
files = [
    "Makefile", "control", "JianChang.plist", "JianChangWeChat.plist",
    "JianChangDouyin.plist", "JianChangDoubao.plist", "JianChangDesktopWake.plist",
    "gate.h", "Tweak.xm",
    "WeChatMini.mm", "DouyinMini.mm", "DoubaoMini.mm", "DesktopWake.mm",
    "postinst", "prerm", "pack_deb.py", "verify_deb.py",
    "prefs/Makefile", "prefs/JianChangPrefs.xm",
    "prefs/Resources/Info.plist", "prefs/Resources/Root.plist",
    "prefs/Resources/JianChangEntry.plist",
    "stubs/Preferences/Preferences.h", "stubs/PreferencesStub.m",
]
for f in files:
    if not os.path.isfile(os.path.join(root, f)):
        fail("missing " + f)
print("1) file list OK (%d files)" % len(files))

# 2) 注入范围：主 tweak 只注入 SpringBoard/Minis/Notes，三个 app 由各自独立 plist 隔离注入
main_f = plistlib.load(open(os.path.join(root, "JianChang.plist"), "rb"))
if main_f.get("Filter", {}).get("Bundles") != ['com.apple.springboard', 'com.openminis.app', 'com.apple.mobilenotes'] or set(main_f["Filter"].keys()) != {"Bundles"}:
    fail("JianChang.plist filter mismatch: %r" % main_f)
def bundle_of(rel):
    d = plistlib.load(open(os.path.join(root, rel), "rb"))
    b = d.get("Filter", {}).get("Bundles")
    if not isinstance(b, list) or len(b) != 1:
        fail(rel + " must contain exactly one Bundle filter")
    return b[0]
if bundle_of("JianChangWeChat.plist") != "com.tencent.xin": fail("WeChat plist bundle mismatch")
if bundle_of("JianChangDouyin.plist") != "com.ss.iphone.ugc.aweme.lite": fail("Douyin plist bundle mismatch")
if bundle_of("JianChangDoubao.plist") != "com.bot.doubao": fail("Doubao plist bundle mismatch")
if bundle_of("JianChangDesktopWake.plist") != "com.apple.springboard": fail("DesktopWake plist bundle mismatch")
print("2) injection scope OK (main = SpringBoard+Minis+Notes; DesktopWake = SpringBoard; WeChat/Douyin/Doubao isolated per-bundle)")

# 3) 设置面板：当前分支只保留“注销后桌面唤醒”主开关，默认开
root_pl = plistlib.load(open(os.path.join(root, "prefs/Resources/Root.plist"), "rb"))
cells = root_pl["items"]
switches = {c.get("key"): c.get("default") for c in cells if c.get("cell") == "PSSwitchCell"}
if switches != {"JCLogoutDeskWake": True}:
    fail("switch keys/defaults mismatch: %r" % switches)
if root_pl.get("title") != "键畅":
    fail("settings title must be 键畅")
if not any(c.get("cell") == "PSButtonCell" and c.get("action") == "showResult:" for c in cells):
    fail("showResult button missing")
entry = plistlib.load(open(os.path.join(root, "prefs/Resources/JianChangEntry.plist"), "rb"))["entry"]
if entry.get("bundle") != "JianChangPrefs" or entry.get("detail") != "JianChangListController" or entry.get("label") != "键畅":
    fail("PreferenceLoader entry mismatch")
info = plistlib.load(open(os.path.join(root, "prefs/Resources/Info.plist"), "rb"))
if info["CFBundleExecutable"] != "JianChangPrefs" or info["CFBundleIdentifier"] != "com.local.jianchang.prefs":
    fail("prefs Info.plist mismatch")
print("3) settings plists OK (single JCLogoutDeskWake switch default ON, showResult button, PS entry)")

# 4) 版本与包元数据一致（1.0.38）
control = read("control")
for k, v in [("Package", "com.local.jianchang"), ("Name", "JianChang"),
             ("Version", "1.0.38"), ("Architecture", "iphoneos-arm64e"),
             ("Depends", "mobilesubstrate, preferenceloader")]:
    if not re.search(r"^%s:\s*%s\s*$" % (k, re.escape(v)), control, re.M):
        fail("control missing %s: %s" % (k, v))
if "firmware" in control:
    fail("control must not contain firmware")
if info.get("CFBundleShortVersionString") != "1.0.38" or info.get("CFBundleVersion") != "1.0.38":
    fail("prefs version fields mismatch")
mk = read("Makefile")
if "THEOS_PACKAGE_SCHEME = roothide" not in mk or "ARCHS = arm64 arm64e" not in mk or "latest:15.0" not in mk or "SUBPROJECTS += prefs" not in mk:
    fail("Makefile roothide/arm64+arm64e/iOS15/prefs config mismatch")
print("4) control & Makefile & version 1.0.38 OK")

# 5) 隔离模块源码：bundle id 各归其位，不交叉
mods = {"WeChatMini.mm": "com.tencent.xin", "DouyinMini.mm": "com.ss.iphone.ugc.aweme.lite", "DoubaoMini.mm": "com.bot.doubao"}
all_ids = set(mods.values())
for rel, bid in mods.items():
    s = read(rel)
    if bid not in s:
        fail(rel + " missing own bundle id " + bid)
    for other in all_ids - {bid}:
        if other in s:
            fail(rel + " must not reference other app %s" % other)
    for good in ["UIRemoteKeyboardWindow", "remoteKeyboardWindowForScreen:", "UIKeyboardDidShowNotification",
                 "UIKeyboardDidHideNotification", "resignFirstResponder", "CACurrentMediaTime()"]:
        if good not in s:
            fail(rel + " missing expected token " + good)
    for bad in ["NSTimer", "dispatch_source", "@synchronized", "OSSpinLock", "os_unfair_lock",
                "/var/jb/var/mobile", "setText:", "makeKeyAndVisible", "setCurrentInputMode"]:
        if bad in s:
            fail(rel + " contains forbidden token " + bad)
print("5) isolated modules OK (WeChat/Douyin/Doubao own bundle only, no timers/locks/forbidden paths)")

# 6) Doubao 启动策略回归门：3s 内 100ms 重试直到主窗口就绪；手势保护窗口以 start 为基准；无 400ms settle
d = read("DoubaoMini.mm")
for good in ["3.0", "100*NSEC_PER_MSEC", "start=CACurrentMediaTime()", "CACurrentMediaTime()-start>4",
             "dispatch_block_cancel(retry)", "if(runner==self)runner=nil"]:
    if good not in d:
        fail("DoubaoMini.mm missing expected strategy token: " + good)
if "400*NSEC_PER_MSEC" in d or "settle" in d:
    fail("DoubaoMini.mm must not contain 400ms settle logic")
g = read("gate.h")
if "allowD" not in g or "shouldYieldD" not in g:
    fail("gate.h helpers missing")
print("6) Doubao strategy OK (3s/100ms retry, gesture bound by start, no settle, safe runner teardown)")

# 7) 主 tweak 静态安全（沿用历史红线）
tweak = read("Tweak.xm")
for bad in ["/var/jb/var/mobile", "NSTimer", "dispatch_source", "UIKeyboardInputModeController",
            "makeKeyAndVisible", "setText:", "jetsam", "AMFI", "PAC", "setCurrentInputMode",
            "@synchronized", "OSSpinLock", "os_unfair_lock"]:
    if bad in tweak:
        fail("Tweak.xm contains forbidden token: " + bad)
for good in ["dispatch_after", "UIKeyboardDidShowNotification", "CFPreferencesCopyAppValue", "%ctor", "isShowingHomescreen", "resignFirstResponder"]:
    if good not in tweak:
        fail("Tweak.xm missing expected token: " + good)
if "com.apple.SpringBoard" in tweak:
    fail("Tweak.xm uses bad SpringBoard bundle name spelling")
dw = read("DesktopWake.mm")
if "JCLogoutDeskWake" not in dw or "JCForceOnce136" in dw:
    fail("DesktopWake.mm switch state mismatch")
if "requestDesktopWakeOnce:" in read("prefs/JianChangPrefs.xm"):
    fail("prefs must not expose legacy requestDesktopWakeOnce:")
print("7) Tweak.xm & DesktopWake.mm static safety OK")

# 8) 维护脚本规则
for script in ["postinst", "prerm"]:
    s = read(script)
    if not s.startswith("#!/bin/sh") or "set +e" not in s or "exit 0" not in s or "killall" in s:
        fail(script + " violates maintainer script rules")
print("8) maintainer scripts OK")

# 9) 可选：产物 Mach-O 实证（传入 artifact 解包目录时）
if outdir:
    expected = []
    for name in ["JianChang.dylib", "JianChangPrefs", "JianChangWeChat.dylib",
                 "JianChangDouyin.dylib", "JianChangDoubao.dylib", "JianChangDesktopWake.dylib"]:
        expected += [name + ".arm64", name + ".arm64e"]
    for name in expected:
        p = os.path.join(outdir, name)
        if not os.path.isfile(p):
            fail("artifact missing " + name)
        data = open(p, "rb").read()
        magic, cpu, sub = struct.unpack_from("<III", data, 0)
        if magic != 0xFEEDFACF: fail(name + " not Mach-O 64")
        if cpu != 0x0100000C: fail(name + " is not arm64 family")
        if name.endswith(".arm64e"):
            if sub != 0x80000002: fail(name + " arm64e ptrauth ABI v0 missing: %#x" % sub)
        else:
            if sub & 0xFF != 0: fail(name + " arm64 subtype unexpected: %#x" % sub)
        # 解析 load commands：install_name 与依赖白名单（零第三方/零插件依赖）
        ncmds = struct.unpack_from("<I", data, 16)[0]
        off = 32; ident = None; deps = []
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack_from("<II", data, off)
            if cmd == 0xD:
                nameoff = struct.unpack_from("<I", data, off + 8)[0]
                ident = data[off + nameoff: off + cmdsize].split(b"\0")[0].decode()
            elif cmd == 0xC:
                nameoff = struct.unpack_from("<I", data, off + 8)[0]
                deps.append(data[off + nameoff: off + cmdsize].split(b"\0")[0].decode())
            off += cmdsize
        for dep in deps:
            if not (dep.startswith("/System/Library/") or dep.startswith("/usr/lib/")):
                fail(name + " has non-system dependency: " + dep)
        if name.startswith("JianChang.dylib"):
            if ident != "@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/JianChang.dylib":
                fail(name + " unexpected install_name: " + str(ident))
        elif name.startswith("JianChang") and ".dylib" in name:
            if ident != "@rpath/" + name.split(".arm64")[0]:
                fail(name + " unexpected install_name: " + str(ident))
        if name.startswith("JianChangPrefs"):
            if "/System/Library/PrivateFrameworks/Preferences.framework/Preferences" not in deps:
                fail(name + " must link Preferences framework")
    print("9) artifact Mach-O OK (%d files: arch/ptrauth ABI/install_name/zero third-party deps)" % len(expected))

print("ALL CHECKS PASSED")
PY
