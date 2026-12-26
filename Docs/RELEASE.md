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
4. Builds a compressed disk image, which opens to a window for dragging SwiftTorrent into
   Applications, and signs it. `Scripts/dmg` holds that window's design.
5. Submits it with `notarytool submit --wait`, staples the ticket and checks it with `spctl`.
6. Writes and signs `appcast.xml`, the update feed, once updates are set up (section 4).

It doesn't publish anything.

## 4. Updates
SwiftTorrent updates itself with [Sparkle](https://sparkle-project.org). It reads `appcast.xml` from the
newest GitHub release, checks the download against a public key built into the app, installs it and opens
again. Every push to `main` publishes such a release (see Automatic builds).

Without a public key in the project, Check for Updates only compares version and build number with the
releases of `UPDATE_GITHUB_REPOSITORY`, and opens the newest disk image in the browser. Builds 5 to 8 were
made that way, so people who have one of them install the next version by hand once.

### Set up once
Run `Scripts/setup-update-key.sh` on your own Mac, with the GitHub CLI signed in. It makes a key pair,
keeps the private key in your login keychain (as “SwiftTorrent”), saves it as the repository's encrypted
secret `SPARKLE_PRIVATE_KEY`, and sets `UPDATE_PUBLIC_KEY` in the build settings. Commit that change.

- **Back up the private key**: `generate_keys --account SwiftTorrent -x <file>`, and keep the file somewhere
  safe, not in the project. Without the key, installed copies can't be updated anymore. `generate_keys` is
  in `build/packages/artifacts/sparkle/Sparkle/bin`.
- Whoever can push to the repository can publish an update that every copy installs.
- `UPDATE_GITHUB_REPOSITORY` must be public, so that the app can download releases without signing in.

### For each notarized release
1. Raise `MARKETING_VERSION` (what people see) and `CURRENT_PROJECT_VERSION` (what Sparkle compares)
   for both targets. An update whose build number isn't higher is ignored.
2. Run `Scripts/package-release.sh`.
3. Create a GitHub release tagged `v<version>`, for example `v1.1`, and attach
   `build/release/updates/SwiftTorrent.dmg` and `build/release/updates/appcast.xml`. Don't mark it as
   a pre-release: the app only looks at the latest full release.

Every later release needs its own `appcast.xml`, because the app always reads the newest one.

### yt-dlp, FFmpeg and QuickJS
They ship inside the media service. With a Developer ID, the build signs each of their programs and
libraries with it and the hardened runtime, which notarization requires. yt-dlp's build is covered
by the GPL and FFmpeg by the LGPL, so releases must keep their licences (Settings › Open Source) and
the links to their source code. Before a release, check for a newer yt-dlp.

### Automatic builds
Every push to `main` runs `.github/workflows/build.yml` on an Apple silicon Mac: it runs the tests,
builds with `Scripts/package-ci.sh` and adds a disk image to Releases, named after the version and the
run's number. These builds are for Apple silicon only and aren't notarized, so macOS asks people to
allow them in System Settings › Privacy & Security. That's only needed the first time: updates that the app
installs itself open right away.

Each one becomes the latest release and carries a signed `appcast.xml`, which installed copies update from.
The commit message is shown in the update window. The run fails before publishing if the secret is missing or
belongs to another key.

Compiled code, packages and the media tools are cached between runs, so a push only compiles what
changed. To start over, delete the caches under Actions › Caches.

To try it on your Mac: `Scripts/package-ci.sh 1`.

## 5. Mac App Store
The App Store installs updates itself and doesn't accept apps with their own updater, or programs that
run outside the sandbox. Before archiving for it, remove:
- the Sparkle package, `App/Integration/Updates`, the `SU…` and `UpdateRepository` keys in `App/Info.plist` and the
  `-spks`/`-spki` exceptions in `App/SwiftTorrent.entitlements`;
- the SwiftTorrent Media Service target, and Video & Audio with it.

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
- [ ] A video downloads and plays from the notarized app, which proves the tools are signed correctly.
- [ ] `spctl -a -vv` accepts the app after notarization.
- [ ] Widgets and Control Center controls show live data (App Group enabled).
- [ ] The first-launch permissions screen appears on a fresh account.
