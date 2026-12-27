#!/usr/bin/env bash
set -euo pipefail

# Default invocation is offline. Only --submit may send a signed image to Apple.
cd "$(dirname "$0")/.."
mode="${1:---check}"
[[ "$mode" == --check || "$mode" == --submit ]] || {
    echo "Usage: bash scripts/distribute.sh [--check|--submit]" >&2
    exit 2
}
for tool in notarytool stapler; do xcrun --find "$tool" >/dev/null; done
identities="$(security find-identity -v -p codesigning | awk -F'"' '$2 ~ /^Developer ID Application: / {print $2}')"
if [[ -z "$identities" ]]; then
    echo "Missing Developer ID Application identity with private key." >&2
    exit 1
fi
identity="${WGLOW_DEVELOPER_ID:-$identities}"
if [[ "$identity" == *$'\n'* ]] || ! grep -Fxq "$identity" <<<"$identities"; then
    echo "Choose one installed Developer ID Application identity with WGLOW_DEVELOPER_ID." >&2
    exit 1
fi
: "${WGLOW_NOTARY_PROFILE:?Set the name of a notarytool keychain profile}"
if [[ "$mode" == --check ]]; then
    echo "Signing identity found. Profile name supplied. No credentials tested or files uploaded."
    exit 0
fi

export WGLOW_STAGING=distribution
stage="$PWD/dist/release-staging"
app="$stage/WGlow.app"
swift test
bash scripts/build_app.sh
codesign --force --options runtime --timestamp --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
codesign -dv --verbose=4 "$app" 2>&1 | grep -F "Authority=$identity"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
name="WGlow-$version-$(uname -m).dmg"
image="$stage/$name"
bash scripts/build_dmg.sh
codesign --force --timestamp --sign "$identity" "$image"
codesign --verify --strict "$image"
xcrun notarytool submit "$image" --keychain-profile "$WGLOW_NOTARY_PROFILE" --wait --output-format json > "$stage/notary.json"
test "$(plutil -extract status raw "$stage/notary.json")" = Accepted
xcrun stapler staple "$image"
xcrun stapler validate "$image"
codesign --verify --strict "$image"
hdiutil verify "$image"
spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
test "$(GetFileInfo -aC "$image")" = 1
xattr -p com.apple.ResourceFork "$image" >/dev/null
mountdir="$(mktemp -d "$stage/check.XXXXXX")"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mountdir" "$image"
trap 'hdiutil detach "$mountdir" >/dev/null; rmdir "$mountdir"' EXIT
codesign --verify --deep --strict "$mountdir/WGlow.app"
spctl --assess --type execute --verbose=2 "$mountdir/WGlow.app"
cmp Resources/AppIcon_Light.icns "$mountdir/.VolumeIcon.icns"
test -s "$mountdir/.background/background.png"
test -s "$mountdir/.DS_Store"
test "$(readlink "$mountdir/Applications")" = /Applications
mkdir -p dist/distribution
ditto --rsrc "$image" "dist/distribution/$name"
shasum -a 256 "dist/distribution/$name"
