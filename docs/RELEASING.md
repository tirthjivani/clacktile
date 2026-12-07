# Releasing Clacktile

One command builds, signs and publishes a release that every installed copy
picks up through its built-in updater.

```sh
scripts/release.sh 1.0.1 --notes "Quieter spacebar, faster start." --dry-run   # rehearse
scripts/release.sh 1.0.1 --notes "Quieter spacebar, faster start."             # publish
```

## Versions

| What | Where | Example |
|------|-------|---------|
| Marketing version (`CFBundleShortVersionString`) | the `VERSION` file | `1.0.1` |
| Build number (`CFBundleVersion`) | `git rev-list --count HEAD` | `42` |

`scripts/build-app.sh` writes both into the bundle's Info.plist with
PlistBuddy (the checked-in `Resources/Info.plist` keeps placeholders). The
updater compares **build numbers**: an update is offered only if its build is
higher than the running one, and a feed whose version goes backwards is
refused too. Release from `main`, whose commit count only grows.

## What `release.sh` does

1. **Preflight.** Clean git tree; `<version>` newer than `VERSION` (or equal,
   for the first release of that version); tag
   `v<version>` unused; the update-signing key is in the login keychain; `gh`
   is logged in as `tirthjivani`; the `origin` remote exists
   (`CLACKTILE_RELEASE_REMOTE` picks another).
2. **Bump.** Writes `VERSION`, commits `Release v<version>`, tags `v<version>`.
3. **Build.** Runs `scripts/build-app.sh` three times (`--arch arm64`,
   `--arch x86_64`, then `--universal`) (signing identity chosen as described
   in the README; Developer ID > Apple Development > Clacktile Code Signing >
   ad-hoc) and checks the built app carries the right version and build and
   passes `codesign --verify --deep --strict`. It refuses an ad-hoc build
   unless `CLACKTILE_ALLOW_ADHOC=1`, because users would lose Input
   Monitoring on that update.
4. **DMGs and zip.** `build/Clacktile-Apple-Silicon.dmg` and
   `build/Clacktile-Intel.dmg` (each the thin app plus an Applications
   shortcut) are what people download. The universal app is zipped for the
   updater: `ditto -c -k --sequesterRsrc --keepParent build/Clacktile.app
   build/Clacktile-<tag>.zip` (ditto keeps the signature's extended
   attributes and symlinks intact, unlike `zip`).
5. **Sign + appcast.** Pipes the private key from the keychain into
   `scripts/sign-update.swift appcast`, which refuses to sign unless the key's
   public half equals `UpdateConfig.publicKeyBase64` (so a release can never be
   signed with a key the apps do not trust), signs the zip bytes with Ed25519
   and writes `build/appcast.json`:

   ```json
   {
     "build" : 42,
     "ed25519" : "<base64 signature of the zip>",
     "length" : 812345,
     "minimumSystemVersion" : "13.0",
     "notes" : "Quieter spacebar, faster start.",
     "publishedAt" : "2026-12-06T12:00:00Z",
     "sha256" : "<hex>",
     "url" : "https://github.com/tirthjivani/clacktile/releases/download/beta-channel/Clacktile-v1.0.1.zip",
     "version" : "1.0.1"
   }
   ```
6. **Publish.** Pushes the branch and tag, uploads the update zip to the
   `beta-channel` feed release, then
   `GH_TOKEN=$(gh auth token -u tirthjivani) gh release create v1.0.1 build/Clacktile-Apple-Silicon.dmg build/Clacktile-Intel.dmg build/appcast.json --repo tirthjivani/clacktile --title "Clacktile 1.0.1" --notes …`.
   The release page shows the two DMGs, `appcast.json` (installed copies
   read `releases/latest/download/appcast.json`, so it must stay on every
   stable release) and GitHub's own source code archives.

The apps read
`https://github.com/tirthjivani/clacktile/releases/latest/download/appcast.json`,
which GitHub always resolves to the newest release's `appcast.json`, so
publishing the release is all it takes. Installed copies notice within a day,
or immediately with *Check for Updates…*.

`--dry-run` does steps 1, 3, 4 and 5 (the build gets the version and build
number the real release would have) and prints the commands of step 6. It
never commits, tags, pushes or uploads; a dirty tree is only a warning. The
outputs land in `build/` (git-ignored).

### First release

The GitHub repository does not exist yet. Before the first real release:

```sh
gh repo create tirthjivani/clacktile --public --source . --remote origin   # as tirthjivani
scripts/release.sh 1.0.0 --notes "First release."
```

`release.sh` normally wants a version newer than `VERSION`; releasing exactly
the current `VERSION` is allowed while its tag does not exist (then there is no
bump commit, only the tag).

## The update-signing key

Updates are signed with an Ed25519 key pair created once by
`scripts/generate-update-key.sh`:

- **private key**: login keychain, generic password, service
  `dev.clacktile.update-signing`, account `ed25519-private` (base64 of the
  32 raw bytes). Never printed, never in the repo.
- **public key**: `UpdateConfig.publicKeyBase64` in
  `Sources/ClacktileCore/Update/UpdateConfig.swift`, compiled into every build.

**Back it up now:** `scripts/export-update-key.sh` prints the steps
(clipboard → password manager, or a copy in iCloud Keychain) and how to restore
it on a new Mac; `scripts/export-update-key.sh --check` confirms the keychain
key matches the app. If the key is lost, installed copies can never verify
another update; their users would have to download a new build by hand. If it
leaks, rotate: generate a new key, ship one release containing the new public
key signed with the *old* key, then sign everything after with the new one.

## Code signing and Input Monitoring

macOS ties the Input Monitoring grant to the app's code-signing identity.

| Identity | Cost | Permission survives updates | Other Macs |
|----------|------|-----------------------------|------------|
| ad-hoc | free | **no**: re-grant after every update | blocked by Gatekeeper |
| Apple Development | free (Apple ID + Xcode) | yes | "unidentified developer" |
| Clacktile Code Signing (self-signed) | free | yes | blocked by Gatekeeper, like ad-hoc |
| Developer ID + notarization | $99/year | yes | opens normally |

The updater adds its own pinning: when the running copy is signed with a real
certificate, an update must satisfy the running app's designated requirement
(same bundle id and signing certificate), checked with `SecStaticCodeCheckValidity`, so a
compromised feed cannot swap in a differently signed app even with a valid
signature. Ad-hoc copies have no stable identity to pin, so for them the
Ed25519 signature is the whole check.

### The DMG window

Each DMG opens on a branded window: `Resources/dmg/background.tiff` (1x and
2x) and `Resources/dmg/DS_Store` (Finder's layout: 660×420 window, no
toolbar, 128 pt icons, the app at (170, 205) and Applications at (490, 205)).

- **Background:** edit `site/tools/dmg.html`, serve `site/`, then run
  `node site/tools/render-dmg.mjs`. Keep the icon centres where they are, or
  regenerate the layout too. Finder draws the icon names in black whatever
  the appearance, so the background puts a light label under each.
- **Layout:** make a writable image with a volume named `Clacktile` holding
  the app, an `Applications` link and `.background/background.tiff`, mount
  it, set the window up through Finder's AppleScript (icon view, no toolbar,
  bounds `{200, 120, 860, 568}`, icon size 128, the background picture and
  the two positions), close it, and copy the volume's `.DS_Store` to
  `Resources/dmg/DS_Store`. The background picture is found by volume name,
  so the volume must stay `Clacktile`.

### The self-signed "Clacktile Code Signing" certificate

Releases after v1.0.1-beta.1 are signed with a self-signed certificate named
`Clacktile Code Signing` (RSA 3072, code signing only, valid until 2046),
kept in the release Mac's login keychain. Its designated requirement is

```
identifier "dev.clacktile.Clacktile" and certificate root = H"c882aa7e341af4609e990cc6d3816d068de1ad98"
```

so every build signed with it is the same app to macOS: Input Monitoring
survives updates, and the updater pins updates to this certificate.

**Back it up.** It is not in any Apple account. If it is lost, the next
release has a new identity: users re-grant Input Monitoring, and copies
already signed with this certificate refuse the update (the pin above), so
they would have to download it by hand. Export it from Keychain Access
(*login → My Certificates → Clacktile Code Signing → Export…*, .p12 with a
strong password) and keep the file somewhere safe, like the update-signing
key. To restore on a new Mac: `security import Clacktile.p12 -k
~/Library/Keychains/login.keychain-db -T /usr/bin/codesign`, then answer
*Always Allow* the first time `codesign` uses it.

`security find-identity -v -p codesigning` does not list it (macOS does not
trust self-signed roots), so `build-app.sh` finds it by name in
`security find-identity -p codesigning`.

### Getting the free Apple Development certificate

1. Install Xcode, open it once, and add your Apple ID in
   *Xcode → Settings → Accounts*.
2. Select the account, *Manage Certificates…*, *+*, *Apple Development*.
3. `security find-identity -v -p codesigning` now lists
   `Apple Development: Your Name (TEAMID)`; `build-app.sh` uses it
   automatically, with the hardened runtime and `--timestamp=none` (Apple's
   timestamp server needs the network, and development signatures are never
   notarized, so a timestamp adds nothing).

The first update from an ad-hoc build to a certificate-signed build changes
the identity once, so Input Monitoring has to be granted one last time.

### Moving to Developer ID + notarization later (no code changes)

1. Join the Apple Developer Program and create a **Developer ID Application**
   certificate (Xcode → Settings → Accounts → Manage Certificates → *+*).
   `build-app.sh` prefers it automatically and signs with
   `--options runtime --timestamp` (a secure timestamp is required for
   notarization).
2. Store notarization credentials once (an app-specific password from
   appleid.apple.com):

   ```sh
   xcrun notarytool store-credentials clacktile-notary \
       --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
   ```
3. Notarize and staple between building and zipping. Run the release in two
   halves, or add these lines to `release.sh` after step 3:

   ```sh
   ditto -c -k --keepParent build/Clacktile.app build/notarize.zip
   xcrun notarytool submit build/notarize.zip --keychain-profile clacktile-notary --wait
   xcrun stapler staple build/Clacktile.app
   spctl --assess --type execute --verbose build/Clacktile.app   # "source=Notarized Developer ID"
   ```
   then zip, sign and publish as usual. (`notarytool` and `stapler` ship with
   Xcode, which you will have installed for the certificate.)
4. Keep the Ed25519 key as it is: the update signature and the Apple
   signature are independent layers.
5. One-time hand-over: a copy signed with an Apple Development certificate
   pins that certificate's designated requirement (it names the certificate's
   common name, e.g. `Apple Development: Your Name (AB12CD34EF)`), and a
   Developer ID build has a different one. So those copies refuse the first
   Developer ID update with "signed by a different developer" - that is the
   pinning doing its job. Install that one release by hand (download the zip
   from GitHub, replace the app); every update after it installs itself
   again. Renewing the *same* certificate keeps its common name, so yearly
   renewals need nothing.

## Testing an update locally

```sh
swift run -c release clacktile-bench --update-test   # the whole pipeline on fake bundles
```

To try the real app against a local feed without publishing anything, build
two versions, run `release.sh <next> --dry-run`, serve `build/` with
`python3 -m http.server --bind 127.0.0.1 8000`, edit the `url` in
`build/appcast.json` to `http://127.0.0.1:8000/Clacktile-<next>.zip`, and point
the installed app at it:

```sh
defaults write dev.clacktile.Clacktile UpdateFeedURL http://127.0.0.1:8000/appcast.json
# ... Check for Updates… in the menu ...
defaults delete dev.clacktile.Clacktile UpdateFeedURL
```

The override only relaxes the URL scheme (it allows `file://` and loopback
`http://`); signature, checksum and bundle checks stay the same. Install
attempts are logged to `~/Library/Caches/Clacktile/Updates/install.log`.

## Why not Sparkle

Sparkle is excellent but brings a framework, an XPC installer and a UI layer.
Clacktile's updater is a few hundred lines: a JSON feed, CryptoKit's Ed25519,
`ditto`, `codesign`, and a 40-line shell helper that swaps the bundle after
the app quits. Downloads run in a short-lived `/usr/bin/curl` process rather
than URLSession: measured on macOS 27, the first URLSession request costs a
process about 0.8 MB that is never returned, and every new session leaves
~25 KB more behind, while a child process leaves Clacktile's footprint exactly
where it was (`clacktile-bench --update-test` checks this).

## Beta releases

```sh
scripts/release.sh 1.0.1 --beta --notes "What to test."   # -> v1.0.1-beta.1, GitHub pre-release
scripts/release.sh 1.0.1 --beta --notes "Fixes."          # -> v1.0.1-beta.2 (needs new commits: build numbers must grow)
scripts/release.sh 1.0.1 --notes "Final."                 # -> v1.0.1 stable
```

- Betas are GitHub **pre-releases**. `releases/latest` (the stable feed every
  copy checks by default) skips pre-releases, so stable users never see them.
- Every release, beta or stable, also uploads its `appcast.json` to the
  `beta-channel` pre-release. Copies on the beta channel read that feed, so
  they get each beta and then the final release.
- Join / leave the beta channel on a Mac: **Get Beta Updates** in the menu
  (1.0.2 and later), or:

  ```sh
  defaults write dev.clacktile.Clacktile BetaUpdates -bool YES   # join
  defaults delete dev.clacktile.Clacktile BetaUpdates            # leave
  ```

  Clacktile 1.0.0 predates the BetaUpdates key; point it at the beta feed with
  `defaults write dev.clacktile.Clacktile UpdateFeedURL https://github.com/tirthjivani/clacktile/releases/download/beta-channel/appcast.json`
  and delete that override once it has updated.
