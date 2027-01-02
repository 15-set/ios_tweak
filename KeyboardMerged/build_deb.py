#!/usr/bin/env python3
"""组装 Keyboardhook + GlassBoard 合并版 deb，并执行七项自检。
用法: python build_deb.py [prefs_bundle_executable]
"""
import gzip, hashlib, io, lzma, os, plistlib, struct, sys, tarfile

ROOT = os.path.dirname(os.path.abspath(__file__))
BASE = os.path.dirname(ROOT)
OUT = os.path.join(ROOT, "com.yourepo.axs.keyboardhook_2.2-6_iphoneos-arm64e.deb")
PREFS_BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "compiled_keyboardhook")

CONTROL = """Package: com.yourepo.axs.keyboardhook
Architecture: iphoneos-arm64e
Name: KeyboardPro
Version: 2.2-6
Description: 自定义系统与微信输入法的外观，包括颜色、按键样式、阴影、边框及圆角效果，并提供独立开关。
Author: baiy, King <qiaozhani000@163.com>
Section: Tweaks
Depends: mobilesubstrate
Recommends: preferenceloader
Conflicts: lym.keyboardhook, com.tsangbaby.kbrc
Icon: https://raw.githubusercontent.com/15-set/ios_tweak/keyboardpro-glassboard-231/KeyboardMerged/assets/KeyboardProIcon.png?v=2.2-6
Maintainer: Axs <qiaozhani000@163.com>
"""

INFO_PLIST = {
    "CFBundleDevelopmentRegion": "English",
    "CFBundleExecutable": "keyboardhook",
    "CFBundleIdentifier": "com.baiy.keyboradhook",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundlePackageType": "BNDL",
    "CFBundleShortVersionString": "2.2",
    "CFBundleSignature": "????",
    "CFBundleVersion": "2.2-6",
    "CFBundleDisplayName": "KeyboardPro",
    "NSPrincipalClass": "KeyboardHookRootListController",
}
PL_ENTRY = {
    "entry": {
        "bundle": "keyboardhook", "cell": "PSLinkCell",
        "detail": "KeyboardHookRootListController", "icon": "icon@2x.png",
        "isController": True, "label": "KeyboardPro",
    }
}

FILES = [
    ("./Library/MobileSubstrate/DynamicLibraries/Keyboardhook.dylib", os.path.join(ROOT, "bin", "Keyboardhook.dylib"), 0o755),
    ("./Library/MobileSubstrate/DynamicLibraries/Keyboardhook.plist",
     os.path.join(ROOT, "assets", "Keyboardhook.plist"), 0o644),
    ("./Library/MobileSubstrate/DynamicLibraries/kbrc.dylib", os.path.join(ROOT, "bin", "kbrc.dylib"), 0o755),
    ("./Library/MobileSubstrate/DynamicLibraries/kbrc.plist", os.path.join(ROOT, "bin", "kbrc.plist"), 0o644),
    ("./Library/PreferenceBundles/keyboardhook.bundle/Info.plist", None, 0o644),
    ("./Library/PreferenceBundles/keyboardhook.bundle/Root.plist", os.path.join(ROOT, "Root.plist"), 0o644),
    ("./Library/PreferenceBundles/keyboardhook.bundle/icon@2x.png",
     os.path.join(ROOT, "assets", "icon@2x.png"), 0o644),
    ("./Library/PreferenceBundles/keyboardhook.bundle/keyboardhook", PREFS_BIN, 0o755),
    ("./Library/PreferenceLoader/Preferences/keyboardhook.plist", None, 0o644),
]

def tar_from(members):
    bio = io.BytesIO()
    with tarfile.open(fileobj=bio, mode="w", format=tarfile.GNU_FORMAT) as tf:
        for name, payload, mode in members:
            info = tarfile.TarInfo(name=name)
            info.mode = mode; info.uid = 0; info.gid = 0
            info.uname = "root"; info.gname = "wheel"; info.mtime = 0
            if payload is not None:
                info.size = len(payload)
                tf.addfile(info, io.BytesIO(payload))
            else:
                info.type = tarfile.DIRTYPE
                tf.addfile(info)
    return bio.getvalue()

def ar_pack(parts):
    bio = io.BytesIO(); bio.write(b"!<arch>\n")
    for name, data in parts:
        hdr = (name.ljust(16)[:16] + "0".ljust(12) + "0".ljust(6) + "0".ljust(6)
               + "100644".ljust(8) + str(len(data)).ljust(10) + "`\n").encode("ascii")
        bio.write(hdr); bio.write(data)
        if len(data) % 2: bio.write(b"\n")
    return bio.getvalue()

def ar_unpack(d):
    out = {}; off = 8
    while off + 60 <= len(d):
        name = d[off:off+16].rstrip(b" ").decode("latin1")
        size = int(d[off+48:off+58].decode("latin1").strip())
        out[name] = d[off+60:off+60+size]
        off += 60 + size + (size % 2)
    return out

def fat_slices(d):
    assert struct.unpack(">I", d[:4])[0] == 0xCAFEBABE, "not FAT"
    n = struct.unpack(">I", d[4:8])[0]
    return [struct.unpack(">IIIII", d[8+i*20:28+i*20]) for i in range(n)]

def verify_cd(d, label):
    sls = fat_slices(d)
    assert len(sls) == 2, f"{label}: expected 2 slices, len={len(d)} slices={sls}"
    total = 0
    for ct, cs, so, sz, _al in sls:
        o = so + 32; n = struct.unpack("<I", d[so+16:so+20])[0]
        cs_off = None
        for _ in range(n):
            cmd, cms = struct.unpack("<II", d[o:o+8])
            if cmd == 0x1D: cs_off, cs_sz = struct.unpack("<II", d[o+8:o+16])
            o += cms
        assert cs_off is not None
        sb = so + cs_off
        assert struct.unpack(">I", d[sb:sb+4])[0] == 0xFADE0CC0
        cnt = struct.unpack(">I", d[sb+8:sb+12])[0]
        for i in range(cnt):
            typ, off = struct.unpack(">II", d[sb+12+i*8:sb+20+i*8])
            p = sb + off
            if d[p:p+4] != b"\xfa\xde\x0c\x02": continue
            hashOff, identOff, nSpec, nCode, codeLimit = struct.unpack(">IIIII", d[p+16:p+36])
            hs, ht, pshift = d[p+36], d[p+37], d[p+39]
            ps = 1 << pshift
            hfn = hashlib.sha1 if ht == 1 else hashlib.sha256
            hstart = p + hashOff
            for j in range(nCode):
                st = j * ps; en = min(st + ps, codeLimit)
                page = d[so+st:so+en] if st < codeLimit else b""
                want = hfn(page).digest()[:hs]
                assert d[hstart+j*hs:hstart+(j+1)*hs] == want, f"{label} slice {hex(so)} CD {hex(typ)} page {j}"
                total += 1
    print(f"  {label}: FAT2, CD pages {total}/{total} OK")

def main():
    assert os.path.isfile(PREFS_BIN), PREFS_BIN
    payloads = {}
    for name, src, mode in FILES:
        if src is None:
            if name.endswith("Info.plist"): payloads[name] = plistlib.dumps(INFO_PLIST, fmt=plistlib.FMT_XML)
            else: payloads[name] = plistlib.dumps(PL_ENTRY, fmt=plistlib.FMT_XML)
        else:
            assert os.path.isfile(src), src
            payloads[name] = open(src, "rb").read()
    # build dirs（跳过 name 的前导 '.'，统一输出 ./var/... 风格，避免 ././var 双前缀）
    dirs = set()
    for name in payloads:
        seg = name[2:] if name.startswith("./") else name
        p = "./"
        for part in seg.split("/")[:-1]:
            p += part + "/"
            dirs.add(p)
    members = [(d, None, 0o755) for d in sorted(dirs)]
    members += [(n, payloads[n], m) for n, _, m in FILES]
    data_tar = tar_from(members)
    data_lzma = lzma.compress(data_tar, format=lzma.FORMAT_ALONE)
    assert data_lzma[:1] == b"\x5d", "LZMA-ALONE header mismatch"
    ctrl_tar = tar_from([("./control", CONTROL.encode(), 0o644)])
    ctrl_gz = gzip.compress(ctrl_tar, mtime=0)
    deb = ar_pack([("debian-binary", b"2.0\n"), ("control.tar.gz", ctrl_gz), ("data.tar.lzma", data_lzma)])
    open(OUT, "wb").write(deb)
    print("BUILT", OUT, len(deb), "sha256", hashlib.sha256(deb).hexdigest())

    # === self-check ===
    print("=== SELF CHECK ===")
    p = ar_unpack(deb)
    assert set(p.keys()) == {"debian-binary", "control.tar.gz", "data.tar.lzma"}
    assert p["data.tar.lzma"][:1] == b"\x5d"
    with tarfile.open(fileobj=io.BytesIO(lzma.decompress(p["data.tar.lzma"])), mode="r:") as tf:
        names = tf.getnames()
        content = {m.name: tf.extractfile(m).read() for m in tf.getmembers() if m.isfile()}
    assert "./" not in names, "root REGTYPE forbidden"
    for name in payloads:
        assert name in content, "missing " + name
        assert content[name] == payloads[name]
    root = plistlib.loads(content["./Library/PreferenceBundles/keyboardhook.bundle/Root.plist"])
    keys = [i.get("key") for i in root["items"]]
    assert "enableGlassBoard" in keys and "enableCornerRadius" in keys and "cornerRadius" in keys
    assert "enableSystemKeyboardCorner" not in keys and "systemKeyboardCornerRadius" not in keys
    visible = " ".join(str(i.get(k, "")) for i in root["items"] for k in ("label", "footerText"))
    assert "GlassBoard" not in visible, "internal product name must not appear in visible settings text"
    print("  Root.plist: WeChat corner controls and system glass switch present; items", len(keys))
    control_text = gzip.decompress(p["control.tar.gz"]).decode("utf-8")
    assert "Package: com.yourepo.axs.keyboardhook" in control_text
    assert "Name: KeyboardPro" in control_text
    assert "Author: baiy, King" in control_text
    assert "Description: 自定义系统与微信输入法的外观" in control_text
    assert "KeyboardMerged/assets/KeyboardProIcon.png" in control_text
    assert "firmware" not in control_text
    print("  control: single substrate dep, no firmware, Conflicts includes kbrc")
    for k in ("Keyboardhook.dylib", "kbrc.dylib", "keyboardhook"):
        binpath = [n for n in content if n.endswith("/" + k)][0]
        verify_cd(content[binpath], k)
        sls = fat_slices(content[binpath])
        assert {(x[0], x[1]) for x in sls} == {(0x0100000C, 0), (0x0100000C, 0x80000002)}
    prefs = content["./Library/PreferenceBundles/keyboardhook.bundle/keyboardhook"]
    assert b"KeyboardHookRootListController" in prefs, "prefs controller class missing"
    assert b"specifiers" in prefs and b"loadSpecifiersFromPlistName" in prefs, "prefs specifier loader missing"
    assert plistlib.loads(content["./Library/PreferenceBundles/keyboardhook.bundle/Info.plist"])["CFBundleExecutable"] == "keyboardhook"
    print("  prefs: controller class, specifiers loader, Info.plist executable OK")
    print("ALL CHECKS PASSED")

if __name__ == "__main__":
    main()
