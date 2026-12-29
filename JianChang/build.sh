#!/bin/bash
# 一键编译 JianChang rootless deb（需 macOS/Linux + Theos + iOS 15 SDK）
set -e
cd "$(dirname "$0")"
export THEOS="${THEOS:-/opt/theos}"
if [ ! -f "$THEOS/makefiles/common.mk" ]; then
    echo "ERROR: THEOS not found at $THEOS, set THEOS=/path/to/theos" >&2
    exit 1
fi
make clean package
DEB="packages/com.local.jianchang_1.0.0_iphoneos-arm64.deb"
if [ -f "$DEB" ]; then
    echo "DEB: $(pwd)/$DEB"
    shasum -a 256 "$DEB" || true
else
    echo "ERROR: deb not produced at $DEB" >&2
    exit 1
fi
