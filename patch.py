#!/usr/bin/env python3
"""Exact-version, fail-closed audio-only patch; never change CPU subtype/fixups."""
import hashlib, pathlib, struct, subprocess, sys
root=pathlib.Path(sys.argv[1]); p=root/'Library/MobileSubstrate/DynamicLibraries/MerryChristmas.dylib'
b=bytearray(p.read_bytes()); original=bytes(b)
assert len(b)==336080
assert struct.unpack_from('<I',b,8)[0]==0x80000002
patches=[
 (0x1f0e4,'60010035','1f2003d5','Do not permanently skip startup on secondary-audio hint'),
 (0x1f52c,'084144f9','084544f9','Load Playback category instead of Ambient'),
 (0x1f554,'20070054','1f2003d5','Use common release path even when category already matches'),
 (0x1f588,'59060037','20000014','Always set Playback with mixWithOthers option'),
]
for a,old,new,why in patches:
 assert b[a:a+4]==bytes.fromhex(old),(hex(a),'unexpected original instruction')
 b[a:a+4]=bytes.fromhex(new)
 print(hex(a),old,'->',new,why)
assert b[:0x4000]==original[:0x4000]
assert b[0x40000:]==original[0x40000:]
p.write_bytes(b)
control=root/'DEBIAN/control'
s=control.read_text(); assert 'Version: 0.6.0\n' in s
control.write_text(s.replace('Version: 0.6.0\n','Version: 0.6.0+musicfix1\n'))
print('Unsigned patched SHA256',hashlib.sha256(b).hexdigest())
