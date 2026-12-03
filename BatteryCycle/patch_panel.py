#!/usr/bin/env python3
# 等长 UTF16LE 替换设置面板里已经过时的「等待充满 100%」规则文案。
#
# 面板是编译好的二进制，没有源码；文案以 UTF16LE 硬编码在 __cstring 里，
# arm64 / arm64e 两个 slice 各一份。这里只做「等长替换」：
#   - 不改动文件任何偏移/长度/指针，只替换字符串字节内容
#   - 新文案字符数必须和旧文案完全一致，否则直接报错退出
# 替换会破坏原代码签名，所以调用方随后必须用真正的 ldid -S 重新签名。
import sys
from pathlib import Path

PANEL = sys.argv[1]

# 每条都是 (旧, 新)，新旧字符数必须相同。
REPLACEMENTS = [
    (
        "充满 100% 后拔掉充电器，本轮开始计时（首次使用需充满一次）。",
        "安装后直接开始计时无需充满；插电冻结本轮保留数值，拔电继续新一轮。",
    ),
    (
        "等待充满至 100%",
        "插电中，等待拔电继续",
    ),
]

data = Path(PANEL).read_bytes()
total = 0
for old, new in REPLACEMENTS:
    if len(old) != len(new):
        sys.exit(f"FATAL: 文案不等长: {old!r}({len(old)}) vs {new!r}({len(new)})")
    o = old.encode("utf-16-le")
    n = new.encode("utf-16-le")
    cnt = data.count(o)
    if cnt == 0:
        print(f"WARN: 未找到文案（可能已替换）: {old!r}")
        continue
    data = data.replace(o, n)
    total += cnt
    print(f"patched x{cnt}: {old!r}")

Path(PANEL).write_bytes(data)
print(f"done, total={total} replacements, size={len(data)}")
