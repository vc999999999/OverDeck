#!/bin/bash
# OverDeck DMG 打包：编译 → 生成带 Applications 拖拽入口的 dmg
# 用法：bash scripts/make-dmg.sh [版本号]   （默认读 build.sh 里的 CFBundleShortVersionString）
set -e
cd "$(dirname "$0")/.."

bash build.sh

VERSION="${1:-$(plutil -extract CFBundleShortVersionString raw build/OverDeck.app/Contents/Info.plist)}"
DMG="build/OverDeck-${VERSION}.dmg"
STAGE="build/dmg-stage"

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R build/OverDeck.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"

hdiutil create -volname "OverDeck" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

echo "==> 完成: $DMG"
echo "    分发提示：本地证书签名未经 Apple 公证，接收方首次打开需右键 → 打开，"
echo "    或执行 xattr -dr com.apple.quarantine /Applications/OverDeck.app"