#!/usr/bin/env bash
# Build the Release app and pack it into dist/"Lab Analyzer <version>.dmg".
# DEVELOPER_ID ("Developer ID Application: Name (TEAMID)") signs and notarizes;
# NOTARY_PROFILE is the notarytool keychain profile. Without DEVELOPER_ID the app is ad-hoc signed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PROJ="$ROOT/macos_native/Lab Analyzer"
DD="$ROOT/build/xcode"
APP="$DD/Build/Products/Release/Lab Analyzer.app"
STAGE="$DD/dmg-staging"

[ -f "$PROJ/LlamaRuntime/llama-server" ] || "$ROOT/macos_native/scripts/build-llama-runtime.sh"

sign=(CODE_SIGN_IDENTITY=-)
if [ -n "${DEVELOPER_ID:-}" ]; then
  : "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile}"
  team="$(sed -E 's/.*\(([A-Z0-9]+)\)$/\1/' <<<"$DEVELOPER_ID")"
  sign=(CODE_SIGN_IDENTITY="$DEVELOPER_ID" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$team" OTHER_CODE_SIGN_FLAGS=--timestamp)
fi

xcodebuild -project "$PROJ/Lab Analyzer.xcodeproj" -scheme "Lab Analyzer" -configuration Release \
  -derivedDataPath "$DD" "${sign[@]}" build

notarize() { xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait; }

# stapler fails without a ticket, so it also gates a rejected submission.
if [ -n "${DEVELOPER_ID:-}" ]; then
  ditto -c -k --keepParent "$APP" "$DD/notarize.zip"
  notarize "$DD/notarize.zip"
  rm -f "$DD/notarize.zip"
  xcrun stapler staple "$APP"
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$ROOT/dist/Lab Analyzer $VERSION.dmg"

rm -rf "$STAGE"
mkdir -p "$STAGE" "$ROOT/dist"
ditto "$APP" "$STAGE/Lab Analyzer.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Lab Analyzer" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
rm -rf "$STAGE"

if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --sign "$DEVELOPER_ID" --timestamp "$DMG"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
else
  echo "Ad-hoc signed: after install, run: xattr -dr com.apple.quarantine \"/Applications/Lab Analyzer.app\""
fi

codesign --verify --deep --strict "$APP"
hdiutil verify "$DMG"
echo "DMG:    $DMG"
echo "Size:   $(du -h "$DMG" | cut -f1)"
echo "SHA256: $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
