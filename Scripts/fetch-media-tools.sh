#!/bin/bash
# Prepares the tools behind Video & Audio in Vendor/MediaTools, as small as they can be, where the build
# picks them up and puts them inside the app. The build runs this by itself when they're missing or
# something here has changed.
#   yt-dlp    the official build, repacked by media-tools/shrink.py
#   FFmpeg    built from source by build-ffmpeg.sh
#   QuickJS   the official build
#
# To update a tool, change its version and checksum. yt-dlp's checksums are in each release's
# SHA2-256SUMS.
set -euo pipefail

YTDLP=2026.12.12
YTDLP_SHA=29148ce37b511c90c7df1972b0c42746b20eef22dfc307224a1364ca3b5e1991
QUICKJS=0.19.0
QUICKJS_SHA=7d5cb645b74e3c3f69b5b3b1c0467851d8d6e597c6edff12f60492a5af09e662

root=$(cd "$(dirname "$0")/.." && pwd -P)
out="$root/Vendor/MediaTools"
scripts=$(cat "$root"/Scripts/media-tools/* "$root/Scripts/fetch-media-tools.sh" "$root/Scripts/build-ffmpeg.sh" | shasum -a 256 | cut -c1-12)
stamp="$YTDLP $QUICKJS $scripts"
[ "$(cat "$out/versions" 2>/dev/null || true)" = "$stamp" ] && exit 0

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
get() { # url file sha256
  curl --fail --silent --show-error --location --retry 3 --output "$work/$2" "$1"
  echo "$3  $work/$2" | shasum -a 256 --check --quiet || { echo "error: $2 doesn't match its checksum" >&2; exit 1; }
}
"$root/Scripts/build-ffmpeg.sh"
echo "Fetching yt-dlp $YTDLP and QuickJS ${QUICKJS}…"
get "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP/yt-dlp_macos.zip" yt-dlp.zip "$YTDLP_SHA" & first=$!
get "https://github.com/quickjs-ng/quickjs/releases/download/v$QUICKJS/qjs-darwin-arm64" quickjs "$QUICKJS_SHA"
wait $first

tools="$work/tools"
mkdir -p "$tools/js"
install -m 755 "$root/Vendor/FFmpeg/ffmpeg" "$tools/ffmpeg"
install -m 755 "$work/quickjs" "$tools/quickjs"
install -m 755 "$root/Scripts/media-tools/qjs" "$tools/js/qjs"
install -m 644 "$root/Scripts/media-tools/console.js" "$tools/js/console.js"

# Keep only Apple silicon code, and one copy of Python: the archive repeats it where links belong.
# This uses lipo because "ditto --arch" keeps the Intel code on some versions of macOS.
ditto -xk "$work/yt-dlp.zip" "$tools/yt-dlp"
"$root/Scripts/thin-arm64.sh" "$tools/yt-dlp" > /dev/null
echo "$YTDLP" > "$tools/yt-dlp/version"
internal="$tools/yt-dlp/_internal"
python=$(cd "$internal/Python.framework/Versions" && ls -d 3.*)
if [ ! -L "$internal/Python" ] && cmp -s "$internal/Python" "$internal/Python.framework/Versions/$python/Python"; then
  rm -rf "$internal/Python" "$internal/Python.framework/Python" "$internal/Python.framework/Resources" "$internal/Python.framework/Versions/Current"
  ln -s "$python" "$internal/Python.framework/Versions/Current"
  ln -s Versions/Current/Python "$internal/Python.framework/Python"
  ln -s Versions/Current/Resources "$internal/Python.framework/Resources"
  ln -s "Python.framework/Versions/$python/Python" "$internal/Python"
fi

# The app includes this text already, and yt-dlp only uses SQLite to read browsers' cookies, which
# SwiftTorrent never asks it to.
rm -f "$internal/THIRD_PARTY_LICENSES.txt" "$internal"/python3*/lib-dynload/_sqlite3*.so
codesign --remove-signature "$tools/yt-dlp/yt-dlp_macos"
clang -O1 -o "$work/python" "$root/Scripts/media-tools/python.c"
PYTHONHOME="$internal" PYTHONPATH="$internal/base_library.zip:$(echo "$internal"/python3*/lib-dynload)" PYTHONDONTWRITEBYTECODE=1 \
  "$work/python" "$internal/Python.framework/Versions/$python/Python" -S "$root/Scripts/media-tools/shrink.py" "$tools/yt-dlp" \
  2> "$work/errors" || { cat "$work/errors" >&2; exit 1; }

# Debugging symbols are of no use here, and removing them breaks each file's signature.
find "$tools" -type f ! -name ffmpeg -print0 | while IFS= read -r -d '' file; do
  if file -b "$file" | grep -q Mach-O; then
    if [ "$(basename "$file")" != yt-dlp_macos ]; then strip -x -S "$file" 2> /dev/null; fi
    codesign --force --sign - "$file" 2> /dev/null
  fi
done
# It has to start, and to describe errors rather than crash on them.
"$tools/yt-dlp/yt-dlp_macos" --version | grep -qx "$YTDLP"
("$tools/yt-dlp/yt-dlp_macos" --ignore-config file:///nothing 2>&1 || true) | grep -q "^ERROR: "

echo "$stamp" > "$tools/versions"
rm -rf "$out"
mkdir -p "$(dirname "$out")"
mv "$tools" "$out"
echo "Media tools are ready in Vendor/MediaTools."
