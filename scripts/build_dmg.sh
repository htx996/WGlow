#!/usr/bin/env bash
set -euo pipefail

APP_NAME="WGlow"
VERSION="0.1.2"
ARCH="$(uname -m)"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
BG_PNG="$ROOT_DIR/Resources/dmg_background.png"
ICON_FILE="$ROOT_DIR/Resources/AppIcon_Light.icns"
DMG_STAGING="$DIST_DIR/dmg_staging"
TEMP_DMG="$DIST_DIR/${APP_NAME}-temp.dmg"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-${ARCH}.dmg"
MOUNT_DIR="/Volumes/$APP_NAME"

if [[ ! -d "$APP_BUNDLE" ]]; then
    "$ROOT_DIR/scripts/build_app.sh" "$@"
fi

# Finder targets volumes by name. Never detach or style an already mounted installer.
if [[ -d "$MOUNT_DIR" || "${WGLOW_SIMPLE_DMG:-0}" == "1" ]]; then
    staging="$(mktemp -d "$DIST_DIR/installer.XXXXXX")"
    trap 'rm -rf "$staging"' EXIT
    ditto "$APP_BUNDLE" "$staging/$APP_NAME.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -volname "$APP_NAME" -srcfolder "$staging" -format UDZO -imagekey zlib-level=9 -ov "$DMG_PATH"
    hdiutil verify "$DMG_PATH"
    exit 0
fi

if [[ ! -f "$BG_PNG" || "$ROOT_DIR/scripts/generate_dmg_bg.swift" -nt "$BG_PNG" ]]; then
    swift "$ROOT_DIR/scripts/generate_dmg_bg.swift" "$BG_PNG"
fi

echo "==> Preparing DMG staging directory..."
rm -rf "$DMG_STAGING" "$TEMP_DMG" "$DMG_PATH"
mkdir -p "$DMG_STAGING/.background"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
cp "$BG_PNG" "$DMG_STAGING/.background/background.png"
ln -s /Applications "$DMG_STAGING/Applications"

echo "==> Creating temporary read-write DMG..."
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDRW \
    "$TEMP_DMG"

echo "==> Mounting temporary DMG to configure Finder wizard layout..."
hdiutil attach "$TEMP_DMG" -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR"

# Hide .background directory from Finder
chflags hidden "$MOUNT_DIR/.background" || true

# Apply custom Finder window layout, background image, and icon positions via AppleScript
osascript << EOF || echo "Warning: Finder layout styling skipped."
tell application "Finder"
    tell disk "$APP_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {260, 180, 920, 580}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 120
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.png"
        set position of item "${APP_NAME}.app" of container window to {175, 198}
        set position of item "Applications" of container window to {485, 198}
        close
        open
        update without registering applications
        delay 1
        close
    end tell
end tell
EOF

# Set custom volume icon AFTER Finder osascript (Finder deletes .VolumeIcon.icns and clears the C flag during update on APFS)
if [[ -f "$ICON_FILE" ]]; then
    cp "$ICON_FILE" "$MOUNT_DIR/.VolumeIcon.icns"
    chflags hidden "$MOUNT_DIR/.VolumeIcon.icns"
    /usr/bin/SetFile -a C "$MOUNT_DIR"
    test -s "$MOUNT_DIR/.VolumeIcon.icns"
    if [[ "$(/usr/bin/GetFileInfo -aC "$MOUNT_DIR")" != "1" ]]; then
        echo "Error: Failed to set custom volume icon flag on $MOUNT_DIR" >&2
        exit 1
    fi
fi

sync
hdiutil detach "$MOUNT_DIR" -force || hdiutil detach "$MOUNT_DIR"

echo "==> Compressing final DMG to $DMG_PATH..."
hdiutil convert "$TEMP_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH"
rm -rf "$DMG_STAGING" "$TEMP_DMG"

# Also apply custom icon to the .dmg file itself
if [[ -f "$ICON_FILE" ]]; then
    swift -e "import AppKit; if let img = NSImage(contentsOfFile: \"$ICON_FILE\") { NSWorkspace.shared.setIcon(img, forFile: \"$DMG_PATH\", options: []) }" || true
fi

echo "==> Verifying DMG..."
hdiutil verify "$DMG_PATH"

echo "==> Done! Installer package created at:"
echo "    $DMG_PATH"
