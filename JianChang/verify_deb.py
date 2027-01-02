#!/usr/bin/env python3
"""Verify a packaged JianChang RootHide deb (structure, payload, signatures).

Usage: python3 verify_deb.py <path.deb>
"""
import io, lzma, plistlib, re, struct, sys, tarfile
from pathlib import PurePosixPath

D = "Library/MobileSubstrate/DynamicLibraries/"
B = "Library/PreferenceBundles/JianChangPrefs.bundle/"
EXPECTED = {
    D + "JianChang.dylib", D + "JianChang.plist",
    D + "JianChangDesktopWake.dylib", D + "JianChangDesktopWake.plist",
    D + "JianChangWeChat.dylib", D + "JianChangWeChat.plist",
    D + "JianChangDouyin.dylib", D + "JianChangDouyin.plist",
    D + "JianChangDoubao.dylib", D + "JianChangDoubao.plist",
    B + "JianChangPrefs", B + "Info.plist", B + "Root.plist",
    B + "icon.png", B + "icon@2x.png", B + "icon@3x.png",
    "Library/PreferenceLoader/Preferences/JianChang.plist",
}
FAT_BINS = ["JianChang.dylib", "JianChangDesktopWake.dylib", "JianChangWeChat.dylib",
            "JianChangDouyin.dylib", "JianChangDoubao.dylib", "JianChangPrefs"]


def fail(msg):
    print("FAIL:", msg); sys.exit(1)


def parse_ar(raw):
    if raw[:8] != b"!<arch>\n":
        fail("not an ar archive")
    pos, order, members = 8, [], {}
    while pos + 60 <= len(raw):
        h = raw[pos:pos + 60]
        name = h[:16].decode().strip().rstrip("/")
        size = int(h[48:58].decode().strip())
        members[name] = raw[pos + 60:pos + 60 + size]
        order.append(name)
        pos += 60 + size + (size % 2)
    return order, members


def load_tar(blob):
    return tarfile.open(fileobj=io.BytesIO(blob), mode="r:")


def slices_of(blob, name):
    if blob[:4] != b"\xca\xfe\xba\xbe":
        fail(name + " is not a FAT binary")
    n = struct.unpack_from(">I", blob, 4)[0]
    out = {}
    for i in range(n):
        cpu, sub, off, size, align = struct.unpack_from(">IIIII", blob, 8 + i * 20)
        if cpu != 0x0100000C:
            fail(name + " fat slice not arm64 family")
        out[sub] = blob[off:off + size]
    return out


def check_image(name, img, expect_id):
    if img[:4] != b"\xcf\xfa\xed\xfe":
        fail(name + " slice is not little-endian 64-bit Mach-O")
    ncmds = struct.unpack_from("<I", img, 16)[0]
    off, ident, sig, deps = 32, None, False, []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", img, off)
        if size < 8:
            fail(name + " invalid load command")
        if cmd == 0x1D:
            sig = True
        elif cmd == 0x0D:
            no = struct.unpack_from("<I", img, off + 8)[0]
            ident = img[off + no:off + size].split(b"\0")[0].decode()
        elif cmd == 0x0C:
            no = struct.unpack_from("<I", img, off + 8)[0]
            deps.append(img[off + no:off + size].split(b"\0")[0].decode())
        off += size
    if not sig:
        fail(name + " slice missing LC_CODE_SIGNATURE (not signed)")
    if ident != expect_id:
        fail(name + " install_name %r != %r" % (ident, expect_id))
    for dep in deps:
        if not (dep.startswith("/System/Library/") or dep.startswith("/usr/lib/")):
            fail(name + " non-system dependency: " + dep)
    return deps


def main():
    if len(sys.argv) != 2:
        fail("usage: verify_deb.py <path.deb>")
    raw = open(sys.argv[1], "rb").read()
    order, members = parse_ar(raw)
    if order[:3] != ["debian-binary", "control.tar.xz", "data.tar.xz"]:
        fail("unexpected ar member order: %r" % order)
    if members["debian-binary"] != b"2.0\n":
        fail("debian-binary != 2.0")
    print("1) ar members OK:", ", ".join(order))

    ctar = load_tar(lzma.decompress(members["control.tar.xz"]))
    ctext = ctar.extractfile("control").read().decode() if "control" in ctar.getnames() else \
        ctar.extractfile("./control").read().decode()
    for pat in [r"^Package:\s*com\.local\.jianchang\s*$", r"^Version:\s*1\.0\.38-1\s*$",
                r"^Architecture:\s*iphoneos-arm64e\s*$", r"^Depends:.*mobilesubstrate.*preferenceloader",
                r"^Installed-Size:\s*\d+\s*$"]:
        if not re.search(pat, ctext, re.M):
            fail("control missing pattern: " + pat)
    for sname in ("postinst", "prerm"):
        path = "./" + sname if "./" + sname in ctar.getnames() else sname
        if path not in ctar.getnames():
            fail("control.tar missing " + sname)
        m = ctar.getmember(path)
        if not (m.mode & 0o111):
            fail(sname + " not executable")
        s = ctar.extractfile(path).read().decode()
        if not s.startswith("#!/bin/sh") or "set +e" not in s or "exit 0" not in s or "killall" in s:
            fail(sname + " violates maintainer-script rules")
    for line in ctext.splitlines():
        if line.startswith("Installed-Size:"):
            isz = int(line.split(":", 1)[1])
            break
    print("2) control OK (com.local.jianchang 1.0.38-1 iphoneos-arm64e, Installed-Size=%d)" % isz)

    dtar = load_tar(lzma.decompress(members["data.tar.xz"]))
    dirs, files, conflicts = set(), {}, []
    for m in dtar.getmembers():
        name = m.name[2:] if m.name.startswith("./") else m.name
        if name in ("", ".", "/"):
            if m.isreg():
                fail("root entry written as REGTYPE: %r" % m.name)
            continue
        if m.isdir():
            if name in files:
                conflicts.append(name)
            dirs.add(name)
        elif m.isreg():
            if name in dirs:
                conflicts.append(name)
            files[name] = (m, dtar.extractfile(m).read())
        else:
            fail("unexpected tar member type for " + name)
    if conflicts:
        fail("file/dir name conflicts: %r" % conflicts)
    missing_parents = []
    for name in files:
        parent = PurePosixPath(name).parent
        while str(parent) not in ("", "."):
            if str(parent) not in dirs:
                missing_parents.append((name, str(parent)))
            parent = parent.parent
    if missing_parents:
        fail("missing DIRTYPE parent entries: %r" % missing_parents[:5])
    if set(files) != EXPECTED:
        fail("payload mismatch: missing=%r extra=%r" % (sorted(EXPECTED - set(files)), sorted(set(files) - EXPECTED)))
    for name, (m, _) in files.items():
        want_exec = name in [D + b for b in FAT_BINS if b != "JianChangPrefs"] or name == B + "JianChangPrefs"
        if want_exec and not (m.mode & 0o111):
            fail(name + " not executable")
        if not want_exec and (m.mode & 0o111):
            fail(name + " should not be executable")
    print("3) data.tar structure OK (no root entry, %d dirs all parents present, %d files, no conflicts)" % (len(dirs), len(files)))

    ids = {
        "JianChang.dylib": "@loader_path/.jbroot/" + D + "JianChang.dylib",
        "JianChangDesktopWake.dylib": "@rpath/JianChangDesktopWake.dylib",
        "JianChangWeChat.dylib": "@rpath/JianChangWeChat.dylib",
        "JianChangDouyin.dylib": "@rpath/JianChangDouyin.dylib",
        "JianChangDoubao.dylib": "@rpath/JianChangDoubao.dylib",
        "JianChangPrefs": None,
    }
    for b in FAT_BINS:
        path = (B if b == "JianChangPrefs" else D) + b
        blob = files[path][1]
        sl = slices_of(blob, b)
        if sl.get(0) is None or sl.get(0x80000002) is None:
            fail(b + " must carry arm64 (sub 0) and arm64e (sub 0x80000002) slices, got %r" % [hex(k) for k in sl])
        for sub, img in sl.items():
            check_image(b, img, ids[b])
        if b == "JianChangPrefs":
            deps = check_image(b, sl[0x80000002], None)
            if "/System/Library/PrivateFrameworks/Preferences.framework/Preferences" not in deps:
                fail("JianChangPrefs must link Preferences.framework")
    print("4) Mach-O OK (6 fat binaries: arm64 + arm64e ABI v0, both slices signed, system deps only)")

    def pl(path):
        return plistlib.loads(files[path][1])

    def filter_of(path):
        f = pl(path).get("Filter", {})
        if set(f.keys()) != {"Bundles"}:
            fail(path + " filter must be Bundles-only")
        return f["Bundles"]

    if filter_of(D + "JianChang.plist") != ["com.apple.springboard", "com.openminis.app", "com.apple.mobilenotes"]:
        fail("main filter mismatch")
    if filter_of(D + "JianChangDesktopWake.plist") != ["com.apple.springboard"]:
        fail("DesktopWake filter mismatch")
    if filter_of(D + "JianChangWeChat.plist") != ["com.tencent.xin"]:
        fail("WeChat filter mismatch")
    if filter_of(D + "JianChangDouyin.plist") != ["com.ss.iphone.ugc.aweme.lite"]:
        fail("Douyin filter mismatch")
    if filter_of(D + "JianChangDoubao.plist") != ["com.bot.doubao"]:
        fail("Doubao filter mismatch")
    info = pl(B + "Info.plist")
    if info.get("CFBundleExecutable") != "JianChangPrefs" or info.get("CFBundleIdentifier") != "com.local.jianchang.prefs" \
            or info.get("CFBundleShortVersionString") != "1.0.38" or info.get("CFBundleVersion") != "1.0.38":
        fail("prefs Info.plist mismatch")
    root_pl = pl(B + "Root.plist")
    switches = {c.get("key"): c.get("default") for c in root_pl["items"] if c.get("cell") == "PSSwitchCell"}
    if switches != {"JCLogoutDeskWake": True}:
        fail("Root.plist switches mismatch: %r" % switches)
    if not any(c.get("action") == "showResult:" for c in root_pl["items"]):
        fail("showResult button missing")
    entry = pl("Library/PreferenceLoader/Preferences/JianChang.plist")["entry"]
    if entry.get("bundle") != "JianChangPrefs" or entry.get("detail") != "JianChangListController" \
            or entry.get("label") != "键畅" or entry.get("icon") != "icon.png":
        fail("PreferenceLoader entry mismatch")
    print("5) plists OK (5 filters isolated, prefs bundle + entry verified)")
    print("ALL CHECKS PASSED")


if __name__ == "__main__":
    main()