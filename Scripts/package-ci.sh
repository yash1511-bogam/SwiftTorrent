#!/bin/bash
# Builds Swirl for Apple silicon and packages it as a disk image, without an Apple Developer
# account. GitHub Actions runs this for every push to main; it works the same on a Mac.
#
# The app is signed ad hoc, which Apple silicon needs, but not notarized. For a notarized release,
# use package-release.sh.
#
# With the project's private update key in SPARKLE_PRIVATE_KEY, it also writes appcast.xml, the signed feed
# that lets installed copies update themselves (see Scripts/setup-update-key.sh). RELEASE_NOTES is what the
# update window shows.
#
# Usage: Scripts/package-ci.sh <build-number> [output-folder]
set -euo pipefail

number="${1:?Usage: $0 <build-number> [output-folder]}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
output="${2:-$root/build/ci/output}"
work="$root/build/ci"
products="$work/derived/Build/Products/Release"
# What people see: 0.17, 0.18 and so on, one higher for every release. Updates go by the build number, which
# has to keep rising, so the first part can change at any time.
version="0.$number"
rm -rf "$work/staging" "$output"
mkdir -p "$output"

# Compiled code is cached by content in build/cache, so a fresh checkout only compiles what changed.
# The grep drops notes Xcode prints about having no particular Mac to run on, which building doesn't need.
echo "▸ Building (Release, arm64 only)…"
xcodebuild build \
  -project "$root/Swirl.xcodeproj" \
  -scheme Swirl \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "$work/derived" \
  -clonedSourcePackagesDirPath "$root/build/packages" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CURRENT_PROJECT_VERSION="$number" MARKETING_VERSION="$version" \
  COMPILATION_CACHE_ENABLE_CACHING=YES \
  COMPILATION_CACHE_CAS_PATH="$root/build/cache" \
  COMPILATION_CACHE_LIMIT_SIZE=1G \
  -quiet 2> >(grep -v '\[MT\] IDE' >&2)

echo "▸ Removing Intel code…"
mkdir -p "$work/staging"
app="$work/staging/Swirl.app"
ditto "$products/Swirl.app" "$app"
"$root/Scripts/thin-arm64.sh" "$app"

echo "▸ Signing what changed, from the inside out…"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
service="$app/Contents/XPCServices/Swirl Media Service.xpc"
codesign --force --sign - --preserve-metadata=entitlements,flags "$service"
for item in "$sparkle"/Versions/B/XPCServices/*.xpc "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle" "$app"; do
  codesign --force --sign - --preserve-metadata=entitlements "$item"
done

echo "▸ Checking…"
codesign --verify --deep --strict "$app"
"$root/Scripts/verify-arm64.sh" "$app" | tail -5
tools="$service/Contents/Resources/Tools"
echo "  yt-dlp $("$tools/yt-dlp/yt-dlp_macos" --version), $("$tools/ffmpeg" -version | head -1 | cut -d' ' -f1-3)"

[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ]
[ "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")" = "$number" ]
name="Swirl-$version-arm64.dmg"

echo "▸ Creating ${name}…"
"$root/Scripts/make-dmg.sh" "$app" "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")

key=$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist" 2>/dev/null || true)
if [ -n "$key" ] && [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then
  echo "▸ Signing the update feed…"
  feed=$(plutil -extract SUFeedURL raw "$app/Contents/Info.plist")
  updates="$work/updates"
  rm -rf "$updates"
  mkdir -p "$updates"
  cp "$output/$name" "$updates/"
  if [ -n "${RELEASE_NOTES:-}" ]; then printf '%s\n' "$RELEASE_NOTES" > "$updates/${name%.dmg}.md"; fi
  printf '%s' "$SPARKLE_PRIVATE_KEY" | "$root/build/packages/artifacts/sparkle/Sparkle/bin/generate_appcast" \
    --ed-key-file - --embed-release-notes --maximum-deltas 0 \
    --download-url-prefix "${feed%latest/download/*}download/v$version/" "$updates"
  # With a key that doesn't belong to the app's public key, the feed has no signature, and no copy would accept it.
  grep -q 'sparkle:edSignature="[^"]' "$updates/appcast.xml" || { echo "✗ The private key doesn't match UPDATE_PUBLIC_KEY." >&2; exit 1; }
  grep -q "<sparkle:version>$number</sparkle:version>" "$updates/appcast.xml"
  cp "$updates/appcast.xml" "$output/"
elif [ -n "$key" ] && [ -n "${CI:-}" ]; then
  # Publishing without a feed would leave every installed copy unable to update.
  echo "✗ The secret SPARKLE_PRIVATE_KEY is missing. Run Scripts/setup-update-key.sh." >&2
  exit 1
fi

echo "$version" > "$output/version"
echo "✓ $output/$name ($(du -h "$output/$name" | cut -f1 | tr -d ' '))"
