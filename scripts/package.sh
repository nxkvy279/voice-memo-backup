#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:-0.1.0}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Version must use the format 0.1.0." >&2
    exit 2
fi

arm_bin=$(./scripts/build.sh arm64)
intel_bin=$(./scripts/build.sh x86_64)

stage=$(mktemp -d "${TMPDIR:-/tmp}/voice-memo-package.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/Voice Memo Backup.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS"
lipo -create "$arm_bin" "$intel_bin" -output "$contents/MacOS/VoiceMemoBackup"

cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.voice-memo-backup.mac</string>
  <key>CFBundleName</key><string>Voice Memo Backup</string>
  <key>CFBundleDisplayName</key><string>Voice Memo Backup</string>
  <key>CFBundleExecutable</key><string>VoiceMemoBackup</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
</dict>
</plist>
PLIST

plutil -lint "$contents/Info.plist"
xattr -cr "$app"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
lipo -archs "$contents/MacOS/VoiceMemoBackup"

release="VoiceMemoBackup-$version-macOS.zip"
mkdir -p dist
ditto -c -k --norsrc --keepParent "$app" "$stage/$release"
ditto --norsrc --noextattr --noacl "$app" "dist/Voice Memo Backup.app"
mv "$stage/$release" "dist/$release"
(cd dist && shasum -a 256 "$release" > "$release.sha256")
printf '%s\n' "$PWD/dist/$release"
