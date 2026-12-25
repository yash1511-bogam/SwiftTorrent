#!/bin/bash
# Build phase of the media service: puts yt-dlp, FFmpeg and QuickJS inside it and signs them.
set -euo pipefail
# Without Xcode's many variables, which would change how FFmpeg builds.
env -i HOME="$HOME" PATH=/usr/bin:/bin:/usr/sbin:/sbin TMPDIR="${TMPDIR:-/tmp}" "$SRCROOT/Scripts/fetch-media-tools.sh"

source="$SRCROOT/Vendor/MediaTools"
destination="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Tools"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
stamp="$(cat "$source/versions") $identity"
if [ "$(cat "$destination/embedded" 2>/dev/null || true)" = "$stamp" ]; then
  touch "$destination/embedded"
  exit 0
fi

rm -rf "$destination"
mkdir -p "$destination"
ditto "$source" "$destination"

# Notarization needs every program and library signed by the same developer with the hardened
# runtime. Development builds keep the publishers' own signatures.
if [ "$identity" != "-" ]; then
  find "$destination" -type f -print0 | while IFS= read -r -d '' file; do
    if file -b "$file" | grep -q Mach-O; then
      codesign --force --sign "$identity" --options runtime --timestamp --preserve-metadata=identifier "$file"
    fi
  done
fi
echo "$stamp" > "$destination/embedded"
