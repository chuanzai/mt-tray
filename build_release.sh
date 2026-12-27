#!/bin/bash
# 一键发布打包：生成 dist/mt-tray-<版本>.zip（内含 ad-hoc 签名的 mt-tray.app）
# 用法: ./build_release.sh [版本号]   # 缺省取 git tag / 短 SHA / 日期
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-}"
if [ -z "$VERSION" ]; then
    VERSION="$(git describe --tags --always 2>/dev/null || date +%Y%m%d)"
fi

echo "==> 构建 (swift build -c release)…"
swift build -c release

APP="dist/mt-tray.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/mt-tray "$APP/Contents/MacOS/mt-tray"

echo "==> 生成图标…"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ICONSET="$TMP/mt-tray.iconset"   # iconutil 要求目录名以 .iconset 结尾
mkdir -p "$ICONSET"
swift tools/make-icon.swift "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> 写 Info.plist (版本 $VERSION)…"
sed "s/__VERSION__/$VERSION/g" packaging/Info.plist.tpl > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> ad-hoc 签名…"
codesign --force --sign - "$APP"
codesign -dv "$APP" 2>&1 | head -2 || true

echo "==> 压缩…"
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/mt-tray-$VERSION.zip"
shasum -a 256 "dist/mt-tray-$VERSION.zip"

echo "✓ 完成: dist/mt-tray-$VERSION.zip"