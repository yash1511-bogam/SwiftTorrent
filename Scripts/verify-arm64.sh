#!/bin/zsh
# Verifies that a built SwiftTorrent.app (and everything inside it) is Apple Silicon only.
#
# Usage: Scripts/verify-arm64.sh path/to/SwiftTorrent.app
set -euo pipefail

app="${1:?Usage: $0 path/to/SwiftTorrent.app}"
[[ -d "$app" ]] || { echo "error: $app is not an app bundle" >&2; exit 2; }

failures=0
checked=0
while IFS= read -r -d '' file; do
  # Only Mach-O files matter.
  if ! file -b "$file" | grep -q "Mach-O"; then continue; fi
  checked=$((checked + 1))
  archs=$(lipo -archs "$file" 2>/dev/null || echo "unknown")
  if [[ "$archs" != "arm64" ]]; then
    echo "✗ ${file#$app/}: $archs"
    failures=$((failures + 1))
  else
    echo "✓ ${file#$app/}: arm64"
  fi
done < <(find "$app" -type f -print0)

echo
if [[ $checked -eq 0 ]]; then
  echo "error: no Mach-O binaries found in $app" >&2
  exit 2
fi
if [[ $failures -gt 0 ]]; then
  echo "✗ $failures of $checked binaries are not arm64-only."
  exit 1
fi
echo "✓ All $checked binaries are arm64-only. No Intel slices; Rosetta is never needed."

minimum=$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist" 2>/dev/null || echo "?")
echo "  Minimum macOS: $minimum"
codesign -dv "$app" 2>&1 | grep -E "^(Identifier|TeamIdentifier|Signature)" | sed 's/^/  /' || true
