#!/bin/bash
# Builds SwiftTorrent for Apple silicon and packages it as a disk image, without an Apple Developer
# account. GitHub Actions runs this for every push to main; it works the same on a Mac.
#
# The app is signed ad hoc, which Apple silicon needs, but not notarized. For a notarized release,
# use package-release.sh.
#
# Usage: Scripts/package-ci.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
output="${2:-$root/build/ci/output}"
work="$root/build/ci"
products="$work/derived/Build/Products/Release"
rm -rf "$work/staging" "$output"
mkdir -p "$output"

# Compiled code is cached by content in build/cache, so a fresh checkout only compiles what changed.
# The grep drops notes Xcode prints about having no particular Mac to run on, which building doesn't need.
echo "▸ Building (Release, arm64 only)…"
xcodebuild build \
  -project "$root/SwiftTorrent.xcodeproj" \
  -scheme SwiftTorrent \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$work/derived" \
  -clonedSourcePackagesDirPath "$root/build/packages" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CURRENT_PROJECT_VERSION="$number" \
  COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$root/build/cache" \
  COMPILATION_CACHE_LIMIT_SIZE=1G \
  -quiet 2> >(grep -v '\[MT\] IDE' >&2)

echo "▸ Removing Intel code…"
mkdir -p "$work/staging"
app="$work/staging/SwiftTorrent.app"
ditto "$products/SwiftTorrent.app" "$app"
"$root/Scripts/thin-arm64.sh" "$app"

echo "▸ Signing what changed, from the inside out…"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
service="$app/Contents/XPCServices/SwiftTorrent Media Service.xpc"
codesign --force --sign - --preserve-metadata=entitlements,flags "$service"
for item in "$sparkle"/Versions/B/XPCServices/*.xpc "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle" "$app"; do
  codesign --force --sign - --preserve-metadata=entitlements "$item"
done

echo "▸ Checking…"
codesign --verify --deep --strict "$app"
"$root/Scripts/verify-arm64.sh" "$app" | tail -5
tools="$service/Contents/Resources/Tools"
echo "  yt-dlp $("$tools/yt-dlp/yt-dlp_macos" --version), $("$tools/ffmpeg" -version | head -1 | cut -d' ' -f1-3)"

version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" = "$number" ]
name="SwiftTorrent-$version-$number-arm64.dmg"

echo "▸ Creating ${name}…"
ln -s /Applications "$work/staging/Applications"
# Creating images sometimes fails while the system is still scanning new files.
for attempt in 1 2 3; do
  hdiutil create -volname SwiftTorrent -srcfolder "$work/staging" -ov -format ULFO -quiet "$output/$name" && break
  [ "$attempt" = 3 ] && exit 1
  sleep 5
done
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")

echo "$version" > "$output/version"
echo "✓ $output/$name ($(du -h "$output/$name" | cut -f1 | tr -d ' '))"
