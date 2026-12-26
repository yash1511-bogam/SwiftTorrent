#!/bin/bash
# Sets up the key that lets SwiftTorrent update itself. Run it once, on your own Mac.
#
# It makes a key pair with Sparkle's own tool and keeps the private key in your login keychain. A copy goes
# to the GitHub repository as the encrypted secret SPARKLE_PRIVATE_KEY, so that automatic builds can sign
# updates. The public key goes into the project. The private key is never shown.
#
# Running it again uses the same key. Needs the GitHub CLI (gh), signed in.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
project="$root/SwiftTorrent.xcodeproj/project.xcproj"
keys="$root/build/packages/artifacts/sparkle/Sparkle/bin/generate_keys"
account=SwiftTorrent
[ -x "$keys" ] || { echo "Build SwiftTorrent once first, so Xcode downloads Sparkle: Scripts/package-ci.sh 1" >&2; exit 1; }
gh auth status > /dev/null 2>&1 || { echo "Sign in to GitHub first: gh auth login" >&2; exit 1; }
repository=$(sed -nE 's/.*"UPDATE_GITHUB_REPOSITORY": "([^"]+)".*/\1/p' "$project" | head -1)
[ -n "$repository" ] || { echo "Set UPDATE_GITHUB_REPOSITORY in the build settings first." >&2; exit 1; }

"$keys" --account "$account" -p > /dev/null 2>&1 || "$keys" --account "$account" > /dev/null
public=$("$keys" --account "$account" -p)
[ "$(printf '%s' "$public" | base64 -d | wc -c | tr -d ' ')" = 32 ] || { echo "The key couldn't be read from the keychain." >&2; exit 1; }

# Another key would lock out everyone who already has the app.
current=$(sed -nE 's/.*"UPDATE_PUBLIC_KEY": "([^"]*)".*/\1/p' "$project" | head -1)
if [ -n "$current" ] && [ "$current" != "$public" ]; then
  echo "The project already uses another key. Import that private key instead: $keys --account $account -f <file>" >&2
  exit 1
fi

folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
"$keys" --account "$account" -x "$folder/key" > /dev/null
gh secret set SPARKLE_PRIVATE_KEY --repo "$repository" < "$folder/key"

sed -i '' "s|\"UPDATE_PUBLIC_KEY\": \"[^\"]*\"|\"UPDATE_PUBLIC_KEY\": \"$public\"|" "$project"
echo "✓ Updates are set up for $repository. Public key: $public"
echo "  The private key is in your login keychain, as “${account}”. Without it, installed copies can't be updated anymore."
