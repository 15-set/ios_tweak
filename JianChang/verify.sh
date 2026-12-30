#!/bin/bash
# 工程静态实证自检（本机可跑，不依赖 Theos）
set -e
cd "$(dirname "$0")"
PY="${PYTHON:-python3}"
command -v "$PY" >/dev/null 2>&1 || PY=python

# 一键脚本在当前 shell 环境重建到临时目录，供逐字节比对
TD="$(mktemp -d)"
bash create_project.sh "$TD" >/dev/null

"$PY" - "$TD" <<'PY'
import os, plistlib, re, shutil, sys

root = os.getcwd()
td = sys.argv[1]
files = [
    "Makefile", "control", "JianChang.plist", "Tweak.xm",
    "postinst", "prerm", "create_project.sh", "build.sh",
    "prefs/Makefile", "prefs/JianChangPrefs.xm",
    "prefs/Resources/Info.plist", "prefs/Resources/Root.plist",
    "prefs/Resources/JianChangEntry.plist",
    "stubs/Preferences/Preferences.h", "stubs/PreferencesStub.m",
]
def fail(msg):
    print("FAIL:", msg); sys.exit(1)
for f in files:
    if not os.path.isfile(os.path.join(root, f)):
        fail("missing " + f)
print("1) file list OK (%d files)" % len(files))

def load_plist(rel):
    with open(os.path.join(root, rel), "rb") as fp:
        return plistlib.load(fp)

filt = load_plist("JianChang.plist")
bundles = filt.get("Filter", {}).get("Bundles", [])
if bundles != ['com.apple.springboard', 'com.openminis.app', 'com.apple.mobilenotes'] or set(filt.get("Filter", {}).keys()) != {"Bundles"}:
    fail("filter scope must be Bundles=SpringBoard + Minis + Notes only: %r" % filt)
print("2) injection scope OK (Bundles=SpringBoard, Minis and Notes, no Classes)")

root_pl = load_plist("prefs/Resources/Root.plist")
cells = root_pl["items"]
switches = {c.get("key"): c.get("default") for c in cells if c.get("cell") == "PSSwitchCell"}
want = {"JCEnabled": True, "JCWarmOnce": False, "JCLog": False, "JCQuiet": False, "JCInitOnce": False, "JCRelay": False, "JCNotesRelay": False}
if switches != want:
    fail("switch keys/defaults mismatch: %r" % switches)
if root_pl.get("title") != "键畅":
    fail("settings title must be 键畅")
if not any(c.get("cell") == "PSButtonCell" and c.get("action") == "resetDefaults:" for c in cells):
    fail("resetDefaults button missing")
entry = load_plist("prefs/Resources/JianChangEntry.plist")["entry"]
if entry.get("bundle") != "JianChangPrefs" or entry.get("detail") != "JianChangListController" or entry.get("label") != "键畅":
    fail("PreferenceLoader entry mismatch")
info = load_plist("prefs/Resources/Info.plist")
if info["CFBundleExecutable"] != "JianChangPrefs" or info["CFBundleIdentifier"] != "com.local.jianchang.prefs":
    fail("prefs Info.plist mismatch")
print("3) settings plists OK (7 switches, 6 defaults off, reset button, PS entry)")

control = open(os.path.join(root, "control"), encoding="utf-8").read()
for k, v in [("Package", "com.local.jianchang"), ("Name", "JianChang"),
             ("Version", "1.0.38"), ("Architecture", "iphoneos-arm64e"),
             ("Depends", "mobilesubstrate, preferenceloader")]:
    if not re.search(r"^%s:\s*%s\s*$" % (k, re.escape(v)), control, re.M):
        fail("control missing %s: %s" % (k, v))
if "firmware" in control or "com.apple.springboard" in control:
    fail("control must not contain firmware or filter strings")
mk = open(os.path.join(root, "Makefile"), encoding="utf-8").read()
if "ARCHS = arm64 arm64e" not in mk or "latest:15.0" not in mk or "SUBPROJECTS += prefs" not in mk:
    fail("Makefile roothide/arm64+arm64e/iOS15/prefs config mismatch")
assert "ARCHS = arm64 arm64e" in open("prefs/Makefile").read()
assert info["CFBundleVersion"] == "1.0.38"
label = cells[0].get("label", "")
if "键畅 1.0.38" not in label: fail("visible settings version mismatch: %r" % label)
if info.get("CFBundleShortVersionString") != "1.0.38" or info.get("CFBundleVersion") != "1.0.38": fail("prefs version fields mismatch")
control = open(os.path.join(root, "control"), encoding="utf-8").read()
if "Version: 1.0.38" not in control: fail("package version mismatch")
tweak = open(os.path.join(root, "Tweak.xm"), encoding="utf-8").read()
if "jcNotesOfferShouldWait" not in tweak or "notesRetryUntil=nowJC()+0.80" not in tweak: fail("Notes handoff retry guard missing")
print("4) control & Makefile OK")
print("5) visible/package version and Notes retry guards OK")

tweak = open(os.path.join(root, "Tweak.xm"), encoding="utf-8").read()
for key in ["JCEnabled", "JCWarmOnce", "JCWait", "JCLog", "JCQuiet", "JCInitOnce", "JCRelay", "JCNotesRelay", "JCNotesOffer"]:
    if key not in tweak:
        fail("Tweak.xm missing pref " + key)
for bad in ["/var/jb/var/mobile", "NSTimer", "dispatch_source", "UIKeyboardInputModeController",
            "makeKeyAndVisible", "setText:", "jetsam", "AMFI", "PAC", "setCurrentInputMode"]:
    if bad in tweak:
        fail("Tweak.xm contains forbidden token: " + bad)
for good in ["dispatch_after", "UIKeyboardDidShowNotification", "CFPreferencesCopyAppValue", "isUILocked", "%ctor", "isShowingHomescreen", "notify_cancel", "resignFirstResponder", "afterJC(2.5", "JCWarmResult"]:
    if good not in tweak:
        fail("Tweak.xm missing expected token: " + good)
if "@synchronized" in tweak or "OSSpinLock" in tweak or "os_unfair_lock" in tweak:
    fail("Tweak.xm must not use locks")
assert tweak.count("becomeFirstResponder")==1 and "dispatch_once(" in tweak
assert entry["icon"]=="icon.png" and all(os.path.isfile("prefs/Resources/icon"+suffix+".png") for suffix in ("","@2x","@3x"))
assert "JCWarmOnce\"),NO" in tweak and "showResult:" in open("prefs/JianChangPrefs.xm").read()
assert 'bundleIdentifier isEqualToString:@"com.apple.springboard"' in tweak
assert bundles==['com.apple.springboard', 'com.openminis.app', 'com.apple.mobilenotes'] and 'com.apple.SpringBoard' not in tweak
print("5) Tweak.xm static safety OK (no timers/keepalive/global injection/locks/bad paths)")

for script in ["postinst", "prerm"]:
    s = open(os.path.join(root, script), encoding="utf-8").read()
    if not s.startswith("#!/bin/sh") or "set +e" not in s or "exit 0" not in s or "killall" in s:
        fail(script + " violates maintainer script rules")
for script in ["create_project.sh", "build.sh"]:
    s = open(os.path.join(root, script), encoding="utf-8").read()
    if '"/var/jb/var/mobile' in s or "/var/jb/var/mobile" in s:
        fail(script + " contains forbidden path")
print("6) maintainer scripts OK")

# 一键重建脚本与落盘文件逐字节一致
for f in files:
    if f in ("create_project.sh", "build.sh", "verify.sh"):
        continue
    a = open(os.path.join(root, f), "rb").read()
    b = open(os.path.join(td, f), "rb").read()
    if a != b:
        fail("create_project.sh out of sync with " + f)
print("7) create_project.sh byte-for-byte reproducibility OK")
shutil.rmtree(td, ignore_errors=True)
print("ALL CHECKS PASSED")
PY
