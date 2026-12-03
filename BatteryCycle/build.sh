#!/bin/bash
# 从 Tweak.xm 真正编译 deb。dylib 由 Theos 现场编译/签名，
# 不使用原包里任何已编译的 dylib，避免签名失效导致白苹果。
# 设置面板是纯 UI（原版二进制，已验证不闪退），用 base64 还原后原样打包。

set -e

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SRC_DIR"

echo "== 还原原版设置面板 =="
mkdir -p layout/Library/PreferenceBundles
rm -rf layout/Library/PreferenceBundles/BatteryCycleTimeSettings.bundle
base64 -D -i panel-bundle.b64 -o /tmp/bct-panel.tgz 2>/dev/null || \
    base64 --decode -i panel-bundle.b64 -o /tmp/bct-panel.tgz
tar xzf /tmp/bct-panel.tgz -C layout/Library/PreferenceBundles/
echo "   面板已还原: $(ls layout/Library/PreferenceBundles/BatteryCycleTimeSettings.bundle | tr '\n' ' ')"

echo "== 改面板统计规则文案 + ldid 重签 =="
PANEL="layout/Library/PreferenceBundles/BatteryCycleTimeSettings.bundle/BatteryCycleTimeSettings"
python3 patch_panel.py "$PANEL"
# 等长替换破坏了原签名，必须用真正的 ldid 重签，绝不能手工伪造签名
ldid -S "$PANEL"
echo "   面板已重签"

echo "== 清理旧产物 =="
rm -rf .theos packages

echo "== 编译 =="
make clean >/dev/null 2>&1 || true
make package FINALPACKAGE=1

echo
echo "== 产物 =="
ls -lh packages/*.deb
