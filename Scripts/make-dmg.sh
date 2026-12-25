#!/bin/bash
# Makes the disk image people download. It opens to a window with SwiftTorrent, an arrow and the
# Applications folder, and is compressed as tightly as macOS allows (LZMA).
#
# Usage: Scripts/make-dmg.sh <SwiftTorrent.app> <output.dmg>
set -euo pipefail

app="${1:?Usage: $0 <SwiftTorrent.app> <output.dmg>}"
output="${2:?Usage: $0 <SwiftTorrent.app> <output.dmg>}"
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
volume="$work/volume"
finish() {
  if [ -d "$volume" ]; then hdiutil detach "$volume" -force -quiet || true; fi
  rm -rf "$work"
}
trap finish EXIT
# Disk images can be briefly busy while macOS looks at new files.
retry() { "$@" || { sleep 4; "$@"; } || { sleep 10; "$@"; }; }

python3 -m venv "$work/tools"
"$work/tools/bin/pip" install --quiet --disable-pip-version-check ds_store mac_alias

mkdir "$work/contents"
ditto "$app" "$work/contents/SwiftTorrent.app"
ln -s /Applications "$work/contents/Applications"
cp "$root/Scripts/dmg/background.tiff" "$work/contents/.background.tiff"
retry hdiutil create -volname SwiftTorrent -srcfolder "$work/contents" -fs HFS+ -format UDRW -ov -quiet "$work/draft.dmg"

# The app's icon for the mounted disk, in the sizes Finder shows it.
iconutil --convert iconset --output "$work/app.iconset" "$app/Contents/Resources/AppIcon.icns"
mkdir "$work/disk.iconset"
for size in 16x16 16x16@2x 32x32 32x32@2x 128x128 128x128@2x; do
  if [ -f "$work/app.iconset/icon_$size.png" ]; then cp "$work/app.iconset/icon_$size.png" "$work/disk.iconset/"; fi
done
iconutil --convert icns --output "$work/disk.icns" "$work/disk.iconset"

mkdir "$volume"
retry hdiutil attach "$work/draft.dmg" -mountpoint "$volume" -nobrowse -noautoopen -quiet
"$work/tools/bin/python3" "$root/Scripts/dmg/layout.py" "$volume"
cp "$work/disk.icns" "$volume/.VolumeIcon.icns"
# Finder's flag for "has its own icon".
xattr -wx com.apple.FinderInfo "0000000000000000040000000000000000000000000000000000000000000000" "$volume"
rm -rf "$volume/.fseventsd" "$volume/.Trashes"
sync
retry hdiutil detach "$volume" -quiet
rmdir "$volume" 2>/dev/null || true

rm -f "$output"
retry hdiutil convert "$work/draft.dmg" -format ULMO -quiet -o "$output"
