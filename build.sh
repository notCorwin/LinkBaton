#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT_DIR"

TOOLS_DIR="$ROOT_DIR/scripts"
if [[ -f "$ROOT_DIR/../mono" && -f "$ROOT_DIR/../Shared/Build/swift-app.sh" ]]; then
    TOOLS_DIR="$ROOT_DIR/../Shared/Build"
fi
source "$TOOLS_DIR/swift-app.sh"
source "$TOOLS_DIR/macos-sign.sh"

APP_PATH="$ROOT_DIR/target/LinkBaton.app"
BUNDLE_ID="com.nowaywastaken.csustautologin"
ARCH="${ARCH:-$(uname -m)}"
BUILD_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
SIGN_IDENTITY="$(resolve_codesign_identity "Apple Development:" "Developer ID Application:")"

echo "🔨 正在编译 LinkBaton App (${ARCH}, build ${BUILD_VERSION})..."
BUILD_ARCHS="$ARCH" build_swift_app "$ROOT_DIR" "LinkBaton" "$APP_PATH" "LinkBaton"
cp Info.plist "$APP_PATH/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$APP_PATH/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$APP_PATH/Contents/Info.plist")" == "$BUNDLE_ID" ]]
cp Assets/LinkBaton.icns "$APP_PATH/Contents/Resources/LinkBaton.icns"

[[ "$SIGN_IDENTITY" == "-" ]] && echo "⚠️  使用 ad-hoc 签名（可设置 CODESIGN_IDENTITY 指定固定证书）。" || echo "🔐 使用证书签名：$SIGN_IDENTITY"
sign_app_bundle "$APP_PATH" "$SIGN_IDENTITY" --deep --identifier "$BUNDLE_ID" --verify >/dev/null
swift test
bash install.sh self-test
echo -e "\n✅ 编译完成：$APP_PATH\n🚀 安装并开启自启：bash install.sh"
