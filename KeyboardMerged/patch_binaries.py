#!/usr/bin/env python3
"""合并补丁：
1) kbrc.dylib (GlassBoard): 去掉包身份校验/弹窗；_kbrc_guardTripped 改为读开关文件；
   复用未触发的 _raise 动态绑定槽为 _fopen，并在两个 ctor 入口同样支持开关。
2) Keyboardhook.dylib: 禁用其自带的 UIKBRenderGeometry setRoundRectRadius 自定义半径分支。
3) 两切片重算 CodeDirectory 真实页哈希 + adhoc 标志。
"""
import hashlib, os, struct, sys

BASE = r"C:\Users\Administrator\WorkBuddy\2026-12-03-10-22-08\work\kbrc_merge"
KBRC = os.path.join(BASE, "kbrc", "root", "Library", "MobileSubstrate", "DynamicLibraries", "kbrc.dylib")
KBHOOK = os.path.join(BASE, "kbhook", "root", "var", "jb", "Library", "MobileSubstrate", "DynamicLibraries", "Keyboardhook.dylib")
MARKER = b"/var/jb/var/mobile/Library/Preferences/com.baiy.keyboardhook.glass_off\0"
MODE = b"r\0"

def slices(d):
    assert struct.unpack(">I", d[:4])[0] == 0xCAFEBABE
    n = struct.unpack(">I", d[4:8])[0]
    return [struct.unpack(">IIIII", d[8+i*20:28+i*20]) for i in range(n)]

def text_seg(d, so):
    o = so + 32; n = struct.unpack("<I", d[so+16:so+20])[0]
    for _ in range(n):
        cmd, cms = struct.unpack("<II", d[o:o+8])
        if cmd == 0x19 and d[o+8:o+24].split(b"\0")[0] == b"__TEXT":
            return struct.unpack("<QQQQ", d[o+24:o+56])
        o += cms
    raise RuntimeError("no __TEXT")

def bl(frm, to):
    rel = (to - frm) >> 2
    assert -(1 << 25) <= rel < (1 << 25)
    return struct.pack("<I", 0x94000000 | (rel & 0x3ffffff))

def adr(frm, to, reg=0):
    rel = to - frm
    assert -(1 << 19) <= rel < (1 << 19)
    immlo = rel & 3
    immhi = (rel >> 2) & 0x7ffff
    return struct.pack("<I", 0x10000000 | (immlo << 29) | (immhi << 5) | reg)

def cave_bytes(cave_vm, fopen_stub):
    # 9 instrs (36 bytes), then aligned strings
    code_len = 36
    marker_vm = cave_vm + code_len
    mode_vm = marker_vm + len(MARKER)
    ins = [
        b"\xfd\x7b\xbf\xa9",              # stp x29, x30, [sp, #-0x20]!
        b"\xfd\x03\x00\x91",              # mov x29, sp
        adr(cave_vm + 8, marker_vm, 0),   # adr x0, marker path
        adr(cave_vm + 12, mode_vm, 1),    # adr x1, "r"
        bl(cave_vm + 16, fopen_stub),     # bl _fopen (rebound _raise slot)
        b"\x1f\x00\x00\x71",              # cmp w0, #0
        b"\xe0\x07\x9f\x1a",              # cset w0, ne -> 1 if fopen succeeded (marker EXISTS = disabled)
        b"\xfd\x7b\xc1\xa8",              # ldp x29, x30, [sp], #0x20
        b"\xc0\x03\x5f\xd6",              # ret
    ]
    return b"".join(ins) + MARKER + MODE

def cd_info(d, so):
    o = so + 32; n = struct.unpack("<I", d[so+16:so+20])[0]
    cs = None
    for _ in range(n):
        cmd, cms = struct.unpack("<II", d[o:o+8])
        if cmd == 0x1D:
            cs = struct.unpack("<II", d[o+8:o+16])
        o += cms
    assert cs
    sb = so + cs[0]
    assert struct.unpack(">I", d[sb:sb+4])[0] == 0xFADE0CC0, (hex(so), cs, hex(sb), bytes(d[sb:sb+8]).hex())
    cnt = struct.unpack(">I", d[sb+8:sb+12])[0]
    cds = []
    for i in range(cnt):
        typ, off = struct.unpack(">II", d[sb+12+i*8:sb+20+i*8])
        p = sb + off
        if d[p:p+4] == b"\xfa\xde\x0c\x02":
            hashOff, identOff, nSpecial, nCode, codeLimit = struct.unpack(">IIIII", d[p+16:p+36])
            hashSize, hashType = d[p+36], d[p+37]
            pageShift = d[p+39]
            cds.append((typ, p + hashOff, nSpecial, nCode, codeLimit,
                        hashSize, hashType, 1 << pageShift))
    return cds

def resign_cd(buf, so):
    cds = cd_info(buf, so)
    assert len(cds) >= 1
    for typ, hstart, nspec, ncode, code_limit, hs, ht, ps in cds:
        hfn = hashlib.sha1 if ht == 1 else hashlib.sha256
        for j in range(ncode):
            start = j * ps
            end = min(start + ps, code_limit)
            page = bytes(buf[so+start:so+end]) if start < code_limit else b""
            want = hfn(page).digest()[:hs]
            pos = hstart + j * hs
            buf[pos:pos+hs] = want
    # set flags |= 0x2 on all CDs
    o = so + 32; n = struct.unpack("<I", buf[so+16:so+20])[0]
    for _ in range(n):
        cmd, cms = struct.unpack("<II", buf[o:o+8])
        if cmd == 0x1D:
            sb = so + struct.unpack("<I", buf[o+8:o+12])[0]
            cnt = struct.unpack(">I", buf[sb+8:sb+12])[0]
            assert 0 < cnt < 10, (hex(so), hex(sb), cnt)
            for i in range(cnt):
                typ, off = struct.unpack(">II", buf[sb+12+i*8:sb+20+i*8])
                p = sb + off
                if buf[p:p+4] == b"\xfa\xde\x0c\x02":
                    fl = struct.unpack(">I", buf[p+12:p+16])[0]
                    struct.pack_into(">I", buf, p+12, fl | 0x2)
            break
        o += cms
    return len(cds)

def verify_cd(d, so, label):
    for typ, hstart, nspec, ncode, code_limit, hs, ht, ps in cd_info(d, so):
        hfn = hashlib.sha1 if ht == 1 else hashlib.sha256
        bad = []
        for j in range(ncode):
            start = j * ps
            end = min(start + ps, code_limit)
            page = d[so+start:so+end] if start < code_limit else b""
            want = hfn(page).digest()[:hs]
            if d[hstart+j*hs:hstart+(j+1)*hs] != want: bad.append(j)
        assert not bad, f"{label} CD typ {hex(typ)} mismatch pages {bad[:5]}"
        print(f"  {label} CD {hex(typ)}: {ncode}/{ncode} pages OK")

def cave_ctor_bytes(cave_vm, guard_vm, ctor_vm, arm64e):
    skip = cave_vm + 24
    ins = [
        b"\xaa\x03\x00\x91",                       # mov x9, x30 (save original LR, PAC-signed on arm64e)
        bl(cave_vm + 4, guard_vm),                 # bl _kbrc_guardTripped -> 1 if disabled (marker exists)
        struct.pack("<I", 0x35000000 | (((skip - (cave_vm + 8)) >> 2) & 0x7ffff) << 5),  # cbnz w0, skip (disabled -> skip ctor)
        b"\xf9\x7b\xbf\xa9",                       # stp x29, x9, [sp, #-0x10]! (replay original prologue)
        struct.pack("<I", 0x14000000 | (((ctor_vm + (8 if arm64e else 4) - (cave_vm + 16)) >> 2) & 0x3ffffff)),
        b"\xfe\x01\x00\x91",                       # mov x30, x9 (restore LR)
        # arm64e: LR was signed by pacibsp at ctor entry -> MUST retab to authenticate;
        # arm64: no PAC -> plain ret. (0xD60B5FD6 was an undefined instruction = SIGILL crash!)
        b"\xff\x0b\x5f\xd6" if arm64e else b"\xc0\x03\x5f\xd6",  # retab / ret
    ]
    return b"".join(ins)

def patch_kbrc():
    d = bytearray(open(KBRC, "rb").read())
    # equal-length symbol rename: _raise -> _fopen (6 chars, 4 occurrences)
    cnt = d.count(b"_raise\0")
    assert cnt == 4, cnt
    d = bytearray(bytes(d).replace(b"_raise\0", b"_fopen\0"))
    # (slice_offset, cave_vm, guard_entry, check_entry, fopen_stub, ctors, arm64e)
    cfg = [
        (0x4000, 0xb924, 0x81a0, 0x81b8, 0x9464, [0x4000, 0x4224], False),
        (0x1c000, 0xbc84, 0x8388, 0x83a0, 0x97b8, [0x4000, 0x427c], True),
    ]
    for so, cave_vm, guard, chk, stub, ctors, is_e in cfg:
        vm, vs, fo, fs = text_seg(d, so)
        cave_file = so + fo + (cave_vm - vm)
        assert vm <= cave_vm < vm + vs
        blob = cave_bytes(cave_vm, stub)
        pos = cave_vm + len(blob)
        pad = (-pos) % 4
        blob += b"\0" * pad
        pos += pad
        assert pos % 4 == 0
        for idx, ctor in enumerate(ctors):
            cb = cave_ctor_bytes(pos, guard, ctor, is_e)
            blob += cb
            patch_at = ctor + (4 if is_e else 0)
            assert bytes(d[so+patch_at:so+patch_at+4]) == b"\xfd\x7b\xbf\xa9", (hex(ctor), bytes(d[so+patch_at:so+patch_at+4]).hex())
            d[so+patch_at:so+patch_at+4] = struct.pack("<I", 0x14000000 | ((pos - patch_at) >> 2))
            pos += len(cb)
        assert cave_file + len(blob) <= so + fo + fs
        assert bytes(d[cave_file:so+fo+fs]).strip(b"\0") == b"", "cave not zero"
        d[cave_file:cave_file+len(blob)] = blob
        # guard: b cave
        got = bytes(d[so+guard:so+guard+8])
        assert got.startswith(b"\x48\x00\x00\x90"), (hex(guard), got.hex())
        d[so+guard:so+guard+4] = struct.pack("<I", 0x14000000 | ((cave_vm - guard) >> 2))
        # check async: ret
        got2 = bytes(d[so+chk:so+chk+4])
        assert got2 in (b"\xff\x83\x01\xd1", b"\x7f\x23\x03\xd5"), (hex(chk), got2.hex())
        d[so+chk:so+chk+4] = b"\xc0\x03\x5f\xd6"
        n = resign_cd(d, so)
        print(f"kbrc slice {hex(so)}: cave={hex(cave_vm)} len={len(blob)} guard={hex(guard)} check={hex(chk)} ctors={[hex(x) for x in ctors]} CDs={n}")
    out = os.path.join(BASE, "out_kbrc.dylib")
    open(out, "wb").write(d)
    for so, *_ in cfg: verify_cd(d, so, "kbrc")
    return out

def patch_kbhook():
    d = bytearray(open(KBHOOK, "rb").read())
    cfg = [
        (0x4000, 0x64fc, b"\x20\x01\x00\x37", b"\x02\x00\x00\x14"),  # b 0x6504
        (0x30000, 0x6700, b"\x20\x01\x00\x37", b"\x02\x00\x00\x14"), # b 0x6708
    ]
    for so, addr, old, new in cfg:
        assert bytes(d[so+addr:so+addr+4]) == old, (hex(so), hex(addr), bytes(d[so+addr:so+addr+4]).hex())
        d[so+addr:so+addr+4] = new
        resign_cd(d, so)
        print(f"kbhook slice {hex(so)}: disabled custom radius at {hex(addr)}")
    # strip stale CMS blob (0x10000): modified code invalidates the original cert
    # signature; drop the CMS index entry (count 3 -> 2) so the kernel only sees
    # CD + entitlements, equivalent to ldid -S.
    for ct, cs, so, sz, _al in slices(d):
        o = so + 32
        n = struct.unpack("<I", d[so+16:so+20])[0]
        for _ in range(n):
            cmd, cms = struct.unpack("<II", d[o:o+8])
            if cmd == 0x1D:
                sb = so + struct.unpack("<I", d[o+8:o+12])[0]
                cnt = struct.unpack(">I", d[sb+8:sb+12])[0]
                types = [struct.unpack(">II", d[sb+12+i*8:sb+20+i*8])[0] for i in range(cnt)]
                assert 0x10000 in types and types[0] == 0 and types[1] == 2, types
                struct.pack_into(">I", d, sb+8, 2)
                print(f"kbhook slice {hex(so)} superblob: CMS stripped, count {cnt} -> 2")
            o += cms
    out = os.path.join(BASE, "out_Keyboardhook.dylib")
    open(out, "wb").write(d)
    for so, *_ in cfg: verify_cd(d, so, "kbhook")
    return out

if __name__ == "__main__":
    patch_kbrc()
    patch_kbhook()
