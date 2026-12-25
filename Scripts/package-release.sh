#!/bin/zsh
# Archives, signs, notarizes and packages SwiftTorrent as a disk image for distribution
# outside the Mac App Store, and writes the update feed for Sparkle. It publishes nothing.
# See Docs/RELEASE.md before running.
#
# Required environment:
#   DEVELOPMENT_TEAM   Your 10-character Apple Developer team ID
#   NOTARY_PROFILE     A notarytool keychain profile name
#                      (create once with: xcrun notarytool store-credentials <name>)
set -euo pipefail

: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to your team ID}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to a notarytool keychain profile}"

root="$(cd "$(dirname "$0")/.." && pwd)"
build="$root/build/release"
archive="$build/SwiftTorrent.xcarchive"
export_dir="$build/export"
updates="$build/updates"
dmg="$updates/SwiftTorrent.dmg"
packages="$root/build/packages"
rm -rf "$build"
mkdir -p "$updates"

echo "▸ Archiving (arm64, Release)…"
xcodebuild archive \
  -project "$root/SwiftTorrent.xcodeproj" \
  -scheme SwiftTorrent \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -archivePath "$archive" \
  -clonedSourcePackagesDirPath "$packages" \
  ARCHS=arm64 \
  DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM" \
  CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="Developer ID Application"

echo "▸ Removing Intel code from embedded frameworks…"
"$root/Scripts/thin-arm64.sh" "$archive/Products/Applications/SwiftTorrent.app"

cat > "$build/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$DEVELOPMENT_TEAM</string>
  <key>signingStyle</key><string>automatic</string>
</dict>
</plist>
PLIST

echo "▸ Exporting with Developer ID…"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$export_dir" \
  -exportOptionsPlist "$build/ExportOptions.plist"
app="$export_dir/SwiftTorrent.app"

echo "▸ Verifying architecture…"
"$root/Scripts/verify-arm64.sh" "$app"

echo "▸ Creating disk image…"
staging="$build/dmg"
mkdir -p "$staging"
cp -R "$app" "$staging/"
ln -s /Applications "$staging/Applications"
hdiutil create -volname "SwiftTorrent" -srcfolder "$staging" -ov -format UDZO "$dmg"
codesign --sign "Developer ID Application" --timestamp "$dmg"

echo "▸ Notarizing (this can take a few minutes)…"
xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait

echo "▸ Stapling…"
xcrun stapler staple "$dmg"
spctl --assess --type open --context context:primary-signature -v "$dmg"

version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
feed=$(plutil -extract SUFeedURL raw "$app/Contents/Info.plist")
key=$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist" 2>/dev/null || true)
if [[ "$feed" == *github.com//* || -z "$key" ]]; then
  echo "✓ Ready: $dmg"
  echo "  No update feed: set UPDATE_GITHUB_REPOSITORY and UPDATE_PUBLIC_KEY to turn on updates."
  exit 0
fi

echo "▸ Writing the update feed…"
# Signs the disk image with the private key that generate_keys stored in your keychain.
"$packages/artifacts/sparkle/Sparkle/bin/generate_appcast" \
  --download-url-prefix "${feed%latest/download/*}download/v$version/" \
  "$updates"

echo "✓ Ready. Attach both files to a GitHub release tagged v$version:"
echo "  $dmg"
echo "  $updates/appcast.xml"
