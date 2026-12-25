#!/bin/zsh
# Removes Intel code from everything inside an app or folder. Sparkle and yt-dlp ship as universal
# binaries, while SwiftTorrent is Apple Silicon only.
#
# This changes signed files, so sign the app again afterwards. package-release.sh runs it on the
# archive, before the export step signs everything.
#
# Usage: Scripts/thin-arm64.sh path/to/SwiftTorrent.app
set -euo pipefail

app="${1:?Usage: $0 path/to/SwiftTorrent.app}"
[[ -d "$app" ]] || { echo "error: $app is not an app or folder" >&2; exit 2; }

while IFS= read -r -d '' file; do
  if ! file -b "$file" | grep -q "Mach-O universal"; then continue; fi
  lipo "$file" -thin arm64 -output "$file.arm64"
  # Copy over the original to keep its permissions.
  cat "$file.arm64" > "$file"
  rm "$file.arm64"
  echo "✓ ${file#$app/}"
done < <(find "$app" -type f -print0)
