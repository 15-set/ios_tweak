#!/usr/bin/env python3
"""Assemble the JianChang RootHide deb from the 12 thin CI artifacts.

Usage:
    python3 pack_deb.py <artifact_dir> <output.deb> [--ldid /path/to/ldid]

<artifact_dir> holds six components, each as <name>.arm64 + <name>.arm64e
(the exact layout of the jianchang-ios15-linux artifact).
With --ldid, each thin slice is ad-hoc signed (ldid -S) before merging.
The output is a RootHide deb: payload paths start at Library/..., fat
arm64+arm64e binaries, ar members debian-binary/control.tar.xz/data.tar.xz.
"""
import io, lzma, os, shutil, struct, subprocess, sys, tarfile, tempfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parent
PACKAGE = "com.local.jianchang"
VERSION = "1.0.38-1"
ARCH = "iphoneos-arm64e"

# component -> (payload path, mode)
BINARIES = {
    "JianChang.dylib": ("Library/MobileSubstrate/DynamicLibraries/JianChang.dylib", 0o755),
    "JianChangDesktopWake.dylib": ("Library/MobileSubstrate/DynamicLibraries/JianChangDesktopWake.dylib", 0o755),
    "JianChangWeChat.dylib": ("Library/MobileSubstrate/DynamicLibraries/JianChangWeChat.dylib", 0o755),
    "JianChangDouyin.dylib": ("Library/MobileSubstrate/DynamicLibraries/JianChangDouyin.dylib", 0o755),
    "JianChangDoubao.dylib": ("Library/MobileSubstrate/DynamicLibraries/JianChangDoubao.dylib", 0o755),
    "JianChangPrefs": ("Library/PreferenceBundles/JianChangPrefs.bundle/JianChangPrefs", 0o755),
}
# source plist in repo -> payload path
PLISTS = {
    "JianChang.plist": "Library/MobileSubstrate/DynamicLibraries/JianChang.plist",
    "JianChangDesktopWake.plist": "Library/MobileSubstrate/DynamicLibraries/JianChangDesktopWake.plist",
    "JianChangWeChat.plist": "Library/MobileSubstrate/DynamicLibraries/JianChangWeChat.plist",
    "JianChangDouyin.plist": "Library/MobileSubstrate/DynamicLibraries/JianChangDouyin.plist",
    "JianChangDoubao.plist": "Library/MobileSubstrate/DynamicLibraries/JianChangDoubao.plist",
}
BUNDLE = "Library/PreferenceBundles/JianChangPrefs.bundle"
BUNDLE_FILES = {
    "prefs/Resources/Info.plist": BUNDLE + "/Info.plist",
    "prefs/Resources/Root.plist": BUNDLE + "/Root.plist",
    "prefs/Resources/icon.png": BUNDLE + "/icon.png",
    "prefs/Resources/icon@2x.png": BUNDLE + "/icon@2x.png",
    "prefs/Resources/icon@3x.png": BUNDLE + "/icon@3x.png",
    "prefs/Resources/JianChangEntry.plist": "Library/PreferenceLoader/Preferences/JianChang.plist",
}


def fail(msg):
    raise SystemExit("pack_deb: " + msg)


def read_thin(path):
    data = Path(path).read_bytes()
    magic, cpu, sub = struct.unpack_from("<III", data, 0)
    if magic != 0xFEEDFACF:
        fail(f"{path} is not a little-endian 64-bit Mach-O")
    if cpu != 0x0100000C:
        fail(f"{path} is not arm64 family")
    return data, sub


def has_signature(img):
    ncmds = struct.unpack_from("<I", img, 16)[0]
    off = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", img, off)
        if cmd == 0x1D:
            return True
        off += size
    return False


def sign_thin(ldid, path):
    proc = subprocess.run([ldid, "-S", str(path)], capture_output=True)
    if proc.returncode != 0:
        fail(f"ldid failed on {path}: {proc.stderr.decode(errors='replace')[:300]}")
    img = Path(path).read_bytes()
    if not has_signature(img):
        fail(f"ldid produced no LC_CODE_SIGNATURE for {path}")


def make_fat(slices, align=14):
    """slices: [(cpusubtype, bytes)] -> big-endian FAT_MAGIC universal binary."""
    n = len(slices)
    header_len = 8 + 20 * n
    page = 1 << align
    offsets = []
    cur = page if header_len <= page else ((header_len + page - 1) // page) * page
    for _, img in slices:
        offsets.append(cur)
        cur = ((cur + len(img) + page - 1) // page) * page
    out = bytearray(cur)
    struct.pack_into(">II", out, 0, 0xCAFEBABE, n)
    for i, (sub, img) in enumerate(slices):
        struct.pack_into(">IIIII", out, 8 + 20 * i, 0x0100000C, sub, offsets[i], len(img), align)
        out[offsets[i]:offsets[i] + len(img)] = img
    return bytes(out)


def ar_entry(name, blob):
    header = "%-16s%-12d%-6d%-6d%-8o%-10d`\n" % (name, 0, 0, 0, 0o644, len(blob))
    if len(header) != 60:
        fail("bad ar header for " + name)
    return header.encode("ascii") + blob + (b"\n" if len(blob) % 2 else b"")


def build_tar(files):
    """files: [(path, mode, bytes)] -> USTAR tar with every parent dir as DIRTYPE.

    Root ('.' / './' / '/') is never emitted. Directories are sorted parent
    before child, then regular files; uid/gid/mtime are pinned to 0.
    """
    dirs = set()
    for rel, _, _ in files:
        parts = PurePosixPath(rel).parts
        if not parts or parts[0] in (".", "/"):
            fail("refusing non-library payload path: " + rel)
        for i in range(1, len(parts)):
            dirs.add("/".join(parts[:i]))
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for d in sorted(dirs, key=lambda p: (len(PurePosixPath(p).parts), p)):
            ti = tarfile.TarInfo("./" + d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.mtime = 0
            tar.addfile(ti)
        for rel, mode, data in sorted(files, key=lambda x: x[0]):
            ti = tarfile.TarInfo("./" + rel)
            ti.type = tarfile.REGTYPE
            ti.mode = mode
            ti.size = len(data)
            ti.mtime = 0
            tar.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def control_text():
    base = (ROOT / "control").read_text(encoding="utf-8")
    out = []
    for line in base.splitlines():
        if line.startswith("Version:"):
            out.append("Version: " + VERSION)
        else:
            out.append(line)
    return "\n".join(out)


def main():
    if len(sys.argv) < 3:
        fail("usage: pack_deb.py <artifact_dir> <output.deb> [--ldid <path>]")
    src = Path(sys.argv[1]).resolve()
    out_path = Path(sys.argv[2]).resolve()
    ldid = None
    if "--ldid" in sys.argv:
        ldid = sys.argv[sys.argv.index("--ldid") + 1]

    files = []  # (payload path, mode, bytes)

    # 1) binaries: sign thin slices (optional), merge arm64 + arm64e into fat
    with tempfile.TemporaryDirectory() as td:
        for name, (dest, mode) in BINARIES.items():
            a64 = src / (name + ".arm64")
            a64e = src / (name + ".arm64e")
            if not a64.is_file() or not a64e.is_file():
                fail(f"missing artifact slices for {name}")
            slices = []
            for path, want_sub in ((a64, 0), (a64e, 0x80000002)):
                tmp = Path(td) / (path.name)
                shutil.copyfile(path, tmp)
                _, sub = read_thin(tmp)
                if sub != want_sub:
                    fail(f"{path.name} cpusubtype {sub:#x} != {want_sub:#x}")
                if ldid:
                    if not has_signature(tmp.read_bytes()):
                        sign_thin(ldid, tmp)
                slices.append((sub, tmp.read_bytes()))
            files.append((dest, mode, make_fat(slices)))

    # 2) filter plists and settings bundle
    for rel, dest in PLISTS.items():
        p = ROOT / rel
        if not p.is_file():
            fail("missing " + rel)
        files.append((dest, 0o644, p.read_bytes()))
    for rel, dest in BUNDLE_FILES.items():
        p = ROOT / rel
        if not p.is_file():
            fail("missing " + rel)
        files.append((dest, 0o644, p.read_bytes()))

    # 3) control + maintainer scripts
    total = sum(len(b) for _, _, b in files)
    control = control_text()
    if not control.endswith("\n"):
        control += "\n"
    control += "Installed-Size: %d\n" % ((total + 1023) // 1024)
    ctrl_files = [
        ("control", 0o644, control.encode("utf-8")),
        ("postinst", 0o755, (ROOT / "postinst").read_bytes()),
        ("prerm", 0o755, (ROOT / "prerm").read_bytes()),
    ]

    # control tar entries are emitted with the same "./" prefix as data.tar
    control_tar = build_tar(ctrl_files)
    data_tar = build_tar(files)

    raw = b"!<arch>\n"
    raw += ar_entry("debian-binary", b"2.0\n")
    raw += ar_entry("control.tar.xz", lzma.compress(control_tar, format=lzma.FORMAT_XZ, preset=9))
    raw += ar_entry("data.tar.xz", lzma.compress(data_tar, format=lzma.FORMAT_XZ, preset=9))

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(raw)
    print("Wrote %s (%d bytes, %d payload files, %d dirs)" % (
        out_path, len(raw), len(files), len({p for f, _, _ in files for p in [str(PurePosixPath(f).parent)]})))


if __name__ == "__main__":
    main()
