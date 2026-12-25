#!/bin/bash
# Downloads the tools behind Video & Audio (yt-dlp, FFmpeg and QuickJS) into Vendor/MediaTools,
# where the build picks them up and puts them inside the app. The build runs this by itself when
# they're missing or their versions below have changed.
#
# To update a tool, change its version and checksum. yt-dlp's checksums are in each release's
# SHA2-256SUMS, and FFmpeg's are next to its downloads.
set -euo pipefail

YTDLP=2026.12.12
YTDLP_SHA=29148ce37b511c90c7df1972b0c42746b20eef22dfc307224a1364ca3b5e1991
FFMPEG=1795207104_9.1
FFMPEG_SHA=1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1
FFMPEG_TEAM=KU3N25YGLU
QUICKJS=0.19.0
QUICKJS_SHA=7d5cb645b74e3c3f69b5b3b1c0467851d8d6e597c6edff12f60492a5af09e662

root=$(cd "$(dirname "$0")/.." && pwd -P)
out="$root/Vendor/MediaTools"
stamp="$YTDLP $FFMPEG $QUICKJS $(cat "$root"/Scripts/media-tools/* | shasum -a 256 | cut -c1-12)"
[ "$(cat "$out/versions" 2>/dev/null || true)" = "$stamp" ] && exit 0

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
get() { # url file sha256
  curl --fail --silent --show-error --location --retry 3 --output "$work/$2" "$1"
  echo "$3  $work/$2" | shasum -a 256 --check --quiet || { echo "error: $2 doesn't match its checksum" >&2; exit 1; }
}
echo "Fetching yt-dlp $YTDLP, FFmpeg and QuickJS ${QUICKJS}…"
get "https://github.com/yt-dlp/yt-dlp/releases/download/$YTDLP/yt-dlp_macos.zip" yt-dlp.zip "$YTDLP_SHA" & first=$!
get "https://ffmpeg.martin-riedl.de/download/macos/arm64/$FFMPEG/ffmpeg.zip" ffmpeg.zip "$FFMPEG_SHA" & second=$!
get "https://github.com/quickjs-ng/quickjs/releases/download/v$QUICKJS/qjs-darwin-arm64" quickjs "$QUICKJS_SHA"
wait $first
wait $second

tools="$work/tools"
mkdir -p "$tools/js"
ditto -xk "$work/ffmpeg.zip" "$tools"
codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$FFMPEG_TEAM\"" "$tools/ffmpeg"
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

echo "$stamp" > "$tools/versions"
rm -rf "$out"
mkdir -p "$(dirname "$out")"
mv "$tools" "$out"
echo "Media tools are ready in Vendor/MediaTools."
