#!/usr/bin/env bash
set -euo pipefail

APP_NAME="WGlow"
BIN_NAME="HyperionSwift"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
if [[ "${WGLOW_STAGING:-}" == "distribution" ]]; then
    DIST_DIR="$DIST_DIR/release-staging"
fi
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
SRC_RESOURCES_DIR="$ROOT_DIR/Resources"
ICON_FILE="$SRC_RESOURCES_DIR/AppIcon.icns"
ICON_COMPOSER_DIR="$SRC_RESOURCES_DIR/AppIcon.icon"
ASSETS_CAR_FILE="$SRC_RESOURCES_DIR/Assets.car"
ACTOOL_BIN="${ACTOOL_BIN:-/Applications/Xcode.app/Contents/Developer/usr/bin/actool}"

MIN_MACOS_VERSION="14.0"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
SDK_LINKER_FLAGS=()
if [[ -n "$SDK_VERSION" ]]; then
    SDK_LINKER_FLAGS=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS_VERSION" -Xlinker "$SDK_VERSION")
    echo "==> Linking against macOS SDK $SDK_VERSION (min $MIN_MACOS_VERSION)..."
fi

echo "==> Building $APP_NAME (release)..."
cd "$ROOT_DIR"
swift build -c release "$@" "${SDK_LINKER_FLAGS[@]}"

BIN_PATH="$(swift build -c release "$@" --show-bin-path)/$BIN_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: built binary not found at $BIN_PATH"
    exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
if [[ -f "$ICON_FILE" ]]; then
    cp "$ICON_FILE" "$RESOURCES_DIR/AppIcon.icns"
fi
if [[ -f "$SRC_RESOURCES_DIR/AppIcon_Light.icns" ]]; then
    cp "$SRC_RESOURCES_DIR/AppIcon_Light.icns" "$RESOURCES_DIR/AppIcon_Light.icns"
fi
if [[ -f "$ASSETS_CAR_FILE" ]]; then
    cp "$ASSETS_CAR_FILE" "$RESOURCES_DIR/Assets.car"
elif [[ -d "$ICON_COMPOSER_DIR" && -x "$ACTOOL_BIN" ]]; then
    "$ACTOOL_BIN" "$ICON_COMPOSER_DIR" \
        --compile "$RESOURCES_DIR" \
        --app-icon AppIcon \
        --include-all-app-icons \
        --enable-on-demand-resources NO \
        --development-region zh_CN \
        --target-device mac \
        --platform macosx \
        --minimum-deployment-target 14.0 \
        --output-partial-info-plist /dev/null >/dev/null
fi
for f in "$SRC_RESOURCES_DIR"/menubar_color_18*.png; do
    if [[ -f "$f" ]]; then
        cp "$f" "$RESOURCES_DIR/"
    fi
done

cat > "$CONTENTS_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>WGlow</string>
    <key>CFBundleDisplayName</key>
    <string>WGlow</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.hyperionswift.client</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>WGlow</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.14</string>
    <key>CFBundleVersion</key>
    <string>15</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>WGlow 需要屏幕录制权限以实时采集画面颜色并同步到氛围灯。</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>WGlow 需要本地网络权限以连接局域网内的 WLED 控制器或 Hyperion.ng 服务。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_wled._tcp</string>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST

echo "==> Ad-hoc signing $APP_BUNDLE..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "==> Done! App bundle created at:"
echo "    $APP_BUNDLE"
