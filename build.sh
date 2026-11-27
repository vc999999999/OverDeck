#!/bin/bash
# OverDeck 一键编译脚本（仅需 CommandLineTools，无需 Xcode）
# OVERDECK_SIGN_IDENTITY 可覆盖签名身份；找不到身份时回退 ad-hoc（他人机器可直接编译）
set -e
cd "$(dirname "$0")"

APP="build/OverDeck.app"
BIN_DIR="$APP/Contents/MacOS"

echo "==> 准备本地签名证书（幂等，失败不阻塞编译）..."
bash scripts/setup-signing.sh || echo "!!  签名证书准备失败，本次将回退 ad-hoc 签名"

mkdir -p "$BIN_DIR" "$APP/Contents/Resources"

echo "==> 编译 Swift 源码..."
swiftc -O Sources/*.swift -o "$BIN_DIR/OverDeck"

echo "==> 生成应用图标（assets/AppIcon.png → AppIcon.icns）..."
if [ -f assets/AppIcon.png ]; then
    ICONSET="build/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for size in 16 32 128 256 512; do
        sips -z $size $size assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
        double=$((size * 2))
        sips -z $double $double assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
else
    echo "!!  缺少 assets/AppIcon.png，跳过图标"
fi

echo "==> 生成 Info.plist..."
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.local.overdeck</string>
    <key>CFBundleName</key>
    <string>OverDeck</string>
    <key>CFBundleDisplayName</key>
    <string>OverDeck</string>
    <key>CFBundleExecutable</key>
    <string>OverDeck</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0</string>
    <key>CFBundleVersion</key>
    <string>4</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHumanReadableCopyright</key>
    <string>Local personal use only.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# 沿用旧证书身份签名：TCC 按证书识别，改名/换 bundle id 不丢已授权的辅助功能/屏幕录制
SIGN_IDENTITY="${OVERDECK_SIGN_IDENTITY:-WindowTiler Local Signer}"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_IDENTITY"; then
    echo "==> 使用本地证书签名（重编译不掉辅助功能授权）..."
    codesign --force --deep -s "$SIGN_IDENTITY" "$APP"
else
    echo "!!  未找到签名身份 \"$SIGN_IDENTITY\"，回退 ad-hoc 签名（重编译可能丢失辅助功能授权）"
    codesign --force --deep -s - "$APP"
fi

echo "==> 完成: $APP"