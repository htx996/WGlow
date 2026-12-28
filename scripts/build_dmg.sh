#!/usr/bin/env bash
set -euo pipefail

APP_NAME="WGlow"
ARCH="$(uname -m)"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
if [[ "${WGLOW_STAGING:-}" == "distribution" ]]; then
    DIST_DIR="$DIST_DIR/release-staging"
fi
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
ICON_FILE="$ROOT_DIR/Resources/AppIcon_Light.icns"

if [[ ! -d "$APP_BUNDLE" ]]; then
    "$ROOT_DIR/scripts/build_app.sh" "$@"
fi

# Finder resolves the background alias by volume. Create a fresh image below
# and give each version a distinct name even when older installers are mounted.
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_BUNDLE/Contents/Info.plist")"
VOLUME_NAME="$APP_NAME $VERSION"
MOUNT_DIR="/Volumes/$VOLUME_NAME"

# Never detach a user's disk or silently substitute a plain installer.
if [[ -e "$MOUNT_DIR" ]]; then
    echo "Error: $MOUNT_DIR is in use. Eject the existing installer before packaging." >&2
    exit 1
fi
test -s "$ICON_FILE"
DMG_PATH="$DIST_DIR/$APP_NAME-$VERSION-$ARCH.dmg"
WORK_DIR="$(mktemp -d "$DIST_DIR/installer.XXXXXX")"
DMG_STAGING="$WORK_DIR/staging"
TEMP_DMG="$WORK_DIR/writable.dmg"
OUTPUT="$WORK_DIR/$APP_NAME.dmg"
MOUNTED=0
cleanup_installer() {
    if [[ "$MOUNTED" == 1 ]]; then
        hdiutil detach "$MOUNT_DIR" || return 1
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup_installer EXIT

echo "==> Preparing DMG staging directory..."
mkdir -p "$DMG_STAGING/.background"
ditto "$APP_BUNDLE" "$DMG_STAGING/$APP_NAME.app"
swift "$ROOT_DIR/scripts/generate_dmg_bg.swift" "$DMG_STAGING/.background/background.png"
ln -s /Applications "$DMG_STAGING/Applications"

echo "==> Creating temporary read-write DMG..."
hdiutil create \
    -volname "$VOLUME_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDRW \
    "$TEMP_DMG"

echo "==> Mounting temporary DMG to configure Finder wizard layout..."
hdiutil attach "$TEMP_DMG" -readwrite -noverify -noautoopen -mountpoint "$MOUNT_DIR"
MOUNTED=1

# Hide .background directory from Finder
chflags hidden "$MOUNT_DIR/.background" || true

# Apply custom Finder window layout, background image, and icon positions via AppleScript
osascript << EOF
tell application "Finder"
    tell disk "$VOLUME_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        -- Reserve the 32 pt Finder title bar above the 660 x 400 pt artwork.
        set the bounds of container window to {260, 180, 920, 612}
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
cp "$ICON_FILE" "$MOUNT_DIR/.VolumeIcon.icns"
chflags hidden "$MOUNT_DIR/.VolumeIcon.icns"
/usr/bin/SetFile -a C "$MOUNT_DIR"
cmp "$ICON_FILE" "$MOUNT_DIR/.VolumeIcon.icns"
test "$(/usr/bin/GetFileInfo -aC "$MOUNT_DIR")" = 1
test -s "$MOUNT_DIR/.DS_Store"

sync
hdiutil detach "$MOUNT_DIR"
MOUNTED=0

echo "==> Compressing final DMG..."
hdiutil convert "$TEMP_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUTPUT"
hdiutil verify "$OUTPUT"

# The outer Finder icon is stored in a resource fork on the local file.
swift - "$ICON_FILE" "$OUTPUT" <<'SWIFT'
import AppKit
guard let icon = NSImage(contentsOfFile: CommandLine.arguments[1]),
      NSWorkspace.shared.setIcon(icon, forFile: CommandLine.arguments[2], options: []) else {
    fatalError("Could not apply installer icon")
}
SWIFT
test "$(/usr/bin/GetFileInfo -aC "$OUTPUT")" = 1
xattr -p com.apple.ResourceFork "$OUTPUT" >/dev/null
mv -f "$OUTPUT" "$DMG_PATH"
echo "==> Installer created at $DMG_PATH"
