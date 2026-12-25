# Releasing SwiftTorrent

## 1. Prerequisites
1. An Apple Developer Program membership.
2. Sign in to Xcode › Settings › Apple Accounts with an account on that team.
3. A permanent bundle identifier (the project currently uses a development placeholder).

## 2. Enable the App Group (widgets and controls)
Widgets and Control Center controls read live data through an App Group, which requires a signing
certificate. Development builds without a team leave it out, and the widgets show “Open
SwiftTorrent”. Once a team is set:

1. Add this to both `App/SwiftTorrent.entitlements` and
   `Widget Extension/Widget Extension.entitlements`:
   ```xml
   <key>com.apple.security.application-groups</key>
   <array>
     <string>group.<your bundle identifier></string>
   </array>
   ```
2. Update `AppGroup.id` in `Shared/SharedContainer.swift` to the same identifier.
3. Build once with the team so Xcode registers the group with Apple.

## 3. Distribution outside the Mac App Store (Developer ID + notarization)
Store notarization credentials once:

```sh
xcrun notarytool store-credentials SwiftTorrentNotary \
  --apple-id "<apple id>" --team-id "<TEAMID>" --password "<app-specific password>"
```

Then archive, sign, verify, package, notarize and staple in one step:

```sh
DEVELOPMENT_TEAM=<TEAMID> NOTARY_PROFILE=SwiftTorrentNotary Scripts/package-release.sh
```

The script:
1. Archives the Release configuration for `arm64` only, and removes the Intel code that Sparkle
   ships with (`Scripts/thin-arm64.sh`).
2. Exports with the Developer ID method. The hardened runtime turns on when a team is set; without
   one, macOS would refuse to load the ad-hoc signed Sparkle framework.
3. Runs `Scripts/verify-arm64.sh`.
4. Builds a compressed disk image with an Applications shortcut and signs it.
5. Submits it with `notarytool submit --wait`, staples the ticket and checks it with `spctl`.
6. Writes and signs `appcast.xml`, the update feed, once updates are set up (section 4).

It doesn't publish anything.

## 4. Updates
SwiftTorrent updates itself with [Sparkle](https://sparkle-project.org). It reads `appcast.xml` from
the newest GitHub release, checks the download against a public key built into the app, and installs
it. Until both settings below are filled in, updates stay off and Settings says so.

### Set up once
1. Build the project once so Xcode downloads Sparkle, then run its `generate_keys` tool. Right-click
   Sparkle under Package Dependencies in Xcode, choose Show in Finder, and look in
   `../../artifacts/sparkle/Sparkle/bin`. The tool stores a private key in your keychain and prints
   the public key. Back up the private key (`generate_keys -x <file>`) somewhere safe: without it,
   existing copies of the app may no longer accept your updates.
2. In the project's build settings, set:
   - `UPDATE_PUBLIC_KEY` to the public key.
   - `UPDATE_GITHUB_REPOSITORY` to `owner/name`. The repository must be public, so that the app can
     download releases without signing in.

### For each release
1. Raise `MARKETING_VERSION` (what people see) and `CURRENT_PROJECT_VERSION` (what Sparkle compares)
   for both targets. An update whose build number isn't higher is ignored.
2. Run `Scripts/package-release.sh`.
3. Create a GitHub release tagged `v<version>`, for example `v1.1`, and attach
   `build/release/updates/SwiftTorrent.dmg` and `build/release/updates/appcast.xml`. Don't mark it as
   a pre-release: the app only looks at the latest full release.

Every later release needs its own `appcast.xml`, because the app always reads the newest one.

## 5. Mac App Store
The App Store installs updates itself and doesn't accept apps with their own updater. Before
archiving for it, remove the Sparkle package, `App/Integration/Updates`, the `SU…` keys in
`App/Info.plist` and the `-spks`/`-spki` exceptions in `App/SwiftTorrent.entitlements`.

The app is sandboxed with only the entitlements it needs: outgoing and incoming network access,
the Downloads folder, folders the person chooses (security-scoped bookmarks) and the App Group.
Archive in Xcode (Product › Archive) and distribute with the App Store Connect method. Review
notes should mention that SwiftTorrent is a BitTorrent client for legally distributable content
and accepts incoming peer connections.

## 6. Checklist
- [ ] `xcodebuild test` passes in `Packages/TorrentKit`.
- [ ] `Scripts/verify-arm64.sh` reports arm64-only binaries.
- [ ] `codesign -dv --verbose=4` shows a Developer ID signature with the hardened runtime.
- [ ] An older copy of the app finds and installs the new version.
- [ ] `spctl -a -vv` accepts the app after notarization.
- [ ] Widgets and Control Center controls show live data (App Group enabled).
- [ ] The first-launch permissions screen appears on a fresh account.
