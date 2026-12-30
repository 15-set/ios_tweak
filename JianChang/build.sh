#!/bin/bash
# 一键编译 JianChang roothide deb（需 macOS/Linux + Theos + iOS 15 SDK）
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-/opt/theos}"
if [ ! -f "$THEOS/makefiles/common.mk" ]; then
    echo "ERROR: THEOS not found at $THEOS, set THEOS=/path/to/theos" >&2
    exit 1
fi
make clean package
DEB="$(ls -t packages/com.local.jianchang_1.0.12_iphoneos-arm64e.deb 2>/dev/null | head -1)"
if [ -f "$DEB" ]; then
    echo "DEB: $(pwd)/$DEB"
    shasum -a 256 "$DEB" || true
else
    echo "ERROR: deb not produced at $DEB" >&2
    exit 1
fi
