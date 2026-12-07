#!/usr/bin/env bash
# One-command release: version bump, tag, build, sign, zip, appcast, GitHub.
#
# Usage: scripts/release.sh <version> [--notes "What changed"] [--beta] [--dry-run]
#
#   --beta  publish as a GitHub pre-release tagged v<version>-beta.<n>. Only
#           copies on the beta channel (defaults write dev.clacktile.Clacktile
#           BetaUpdates -bool YES) are offered it; /releases/latest, which
#           everyone else checks, skips pre-releases. Every release (beta or
#           stable) also refreshes the "beta-channel" feed.
#
#   scripts/release.sh 1.0.1 --notes "Faster startup." --dry-run   # rehearse
#   scripts/release.sh 1.0.1 --notes "Faster startup."             # publish
#
# Steps (a dry run does all of them except the ones marked *, and never
# changes the git repository):
#   1. preflight: clean tree*, version > VERSION (or == VERSION for the very
#      first release), tag unused, signing key in
#      the keychain and matching the app, gh logged in as tirthjivani*;
#   2. write VERSION, commit "Release vX", tag vX*;
#   3. scripts/build-app.sh three times: Apple silicon, Intel, and universal
#      (dry run: same version/build injected via env);
#   4. build/Clacktile-Apple-Silicon.dmg and build/Clacktile-Intel.dmg for
#      people to download, and the universal app zipped for the updater as
#      build/Clacktile-<tag>.zip;
#   5. sign the zip with the keychain Ed25519 key (scripts/sign-update.swift),
#      write build/appcast.json;
#   6. push the branch and tag*; upload the zip to the "beta-channel" feed
#      release*, then `gh release create` with the two DMGs + appcast.json*
#      (installed copies read releases/latest/download/appcast.json, so it
#      must stay on every stable release; the zip does not).
#
# Environment: CLACKTILE_RELEASE_REMOTE (default "origin"),
# CLACKTILE_SIGN_IDENTITY (see build-app.sh).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

REPO="tirthjivani/clacktile"
GH_USER="tirthjivani"
REMOTE="${CLACKTILE_RELEASE_REMOTE:-origin}"
SERVICE="dev.clacktile.update-signing"
ACCOUNT="ed25519-private"
MIN_SYSTEM="13.0"

log() { printf '\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

VERSION=""
NOTES=""
DRY_RUN=0
BETA=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --beta) BETA=1; shift ;;
        --notes) [[ $# -ge 2 ]] || die "--notes needs a value"; NOTES="$2"; shift 2 ;;
        --notes=*) NOTES="${1#--notes=}"; shift ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) [[ -z "$VERSION" ]] || die "more than one version given"; VERSION="$1"; shift ;;
    esac
done
[[ -n "$VERSION" ]] || die "usage: scripts/release.sh <version> [--notes \"…\"] [--dry-run]"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3 (got '$VERSION')"
TAG="v$VERSION"
TITLE="Clacktile $VERSION"
CHANNEL_TAG="beta-channel"
if [[ "$BETA" == 1 ]]; then
    git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null \
        && die "v$VERSION is already released as stable; betas must be for a newer version"
    N=$(( $(git tag -l "v$VERSION-beta.*" | wc -l) + 1 ))
    TAG="v$VERSION-beta.$N"
    TITLE="Clacktile $VERSION (beta $N)"
fi
[[ -n "$NOTES" ]] || NOTES="$TITLE"

# 0 if $1 > $2 (dotted numeric versions).
version_gt() {
    local IFS=.
    local -a a=($1) b=($2)
    local i
    for i in 0 1 2 3; do
        local x="${a[i]:-0}" y="${b[i]:-0}"
        ((10#$x > 10#$y)) && return 0
        ((10#$x < 10#$y)) && return 1
    done
    return 1
}

# --- 1. Preflight -----------------------------------------------------------------
log "Preflight ($([[ $DRY_RUN == 1 ]] && echo "DRY RUN" || echo "REAL RELEASE") of Clacktile $VERSION)"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git repository"

if [[ -n "$(git status --porcelain)" ]]; then
    if [[ "$DRY_RUN" == 1 ]]; then
        warn "the working tree has uncommitted changes (a real release would stop here)"
    else
        die "the working tree has uncommitted changes; commit or stash them first"
    fi
fi

CURRENT="$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 0.0.0)"
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    die "tag $TAG already exists"
fi
# Normally a release bumps VERSION. Releasing exactly the current VERSION is
# allowed once (its tag does not exist yet): the very first release.
BUMP=1
if [[ "$VERSION" == "$CURRENT" ]]; then
    # First release of this version, or another beta / the final release of
    # a version that already had betas.
    BUMP=0
else
    version_gt "$VERSION" "$CURRENT" || die "$VERSION is not newer than VERSION ($CURRENT)"
fi

APP_PUB="$(sed -n 's/.*publicKeyBase64 = "\([^"]*\)".*/\1/p' Sources/ClacktileCore/Update/UpdateConfig.swift)"
[[ -n "$APP_PUB" ]] || die "could not read publicKeyBase64 from UpdateConfig.swift"
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1 \
    || die "the update-signing key is not in your login keychain ($SERVICE / $ACCOUNT); see docs/RELEASING.md"

if [[ "$DRY_RUN" == 0 ]]; then
    command -v gh >/dev/null || die "gh (GitHub CLI) is not installed"
    GH_TOKEN_VALUE="$(gh auth token -u "$GH_USER" 2>/dev/null)" \
        || die "gh is not logged in as $GH_USER (run: gh auth login)"
    git remote get-url "$REMOTE" >/dev/null 2>&1 \
        || die "git remote '$REMOTE' does not exist (git remote add $REMOTE https://github.com/$REPO.git)"
fi

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
COMMITS="$(git rev-list --count HEAD)"

# --- 2. Version bump, commit, tag -------------------------------------------------
if [[ "$DRY_RUN" == 1 ]]; then
    # The version and build number the real release would produce.
    export CLACKTILE_VERSION="$VERSION"
    export CLACKTILE_BUILD_NUMBER="$((COMMITS + BUMP))"
    log "Would write VERSION=$VERSION, commit \"Release $TAG\" and tag $TAG (skipped: dry run)"
else
    if [[ "$BUMP" == 1 ]]; then
        printf '%s\n' "$VERSION" > VERSION
        git add VERSION
        git commit -q -m "Release $TAG"
    fi
    git tag -a "$TAG" -m "Clacktile $VERSION"
    log "Tagged $TAG$([[ $BUMP == 1 ]] && echo " on a new \"Release $TAG\" commit")"
fi

# --- 3. Build -----------------------------------------------------------------------
log "Building"
# One thin app per Mac type for the DMGs, then the universal app last: that is
# what the updater installs (on either kind of Mac) and what the checks below see.
rm -rf build/thin && mkdir -p build/thin
for arch in arm64 x86_64; do
    bash scripts/build-app.sh --arch "$arch"
    [[ "$(lipo -archs build/Clacktile.app/Contents/MacOS/Clacktile)" == "$arch" ]] \
        || die "the $arch build is not $arch"
    ditto build/Clacktile.app "build/thin/$arch/Clacktile.app"
done
bash scripts/build-app.sh --universal
APP="build/Clacktile.app"
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
[[ "$BUILT_VERSION" == "$VERSION" ]] || die "built app says version $BUILT_VERSION, expected $VERSION"
EXPECTED_BUILD="${CLACKTILE_BUILD_NUMBER:-$(git rev-list --count HEAD)}"
[[ "$BUILT_BUILD" == "$EXPECTED_BUILD" ]] || die "built app says build $BUILT_BUILD, expected $EXPECTED_BUILD"
codesign --verify --deep --strict "$APP" || die "the built app does not verify"
if codesign -dvv "$APP" 2>&1 | grep -q '^Signature=adhoc'; then
    # An ad-hoc release makes every user re-grant Input Monitoring after the
    # update, so it needs an explicit opt-in.
    [[ "${CLACKTILE_ALLOW_ADHOC:-}" == 1 ]] \
        || die "the build is AD-HOC signed, so users would lose Input Monitoring on update. Restore the 'Clacktile Code Signing' certificate (docs/RELEASING.md), or set CLACKTILE_ALLOW_ADHOC=1 to ship it anyway."
    warn "this release is AD-HOC signed: users must re-grant Input Monitoring after updating to it."
fi

# --- 4. DMGs and the update zip ------------------------------------------------------
# A DMG holds the app and an Applications shortcut to drag it onto, laid
# out on a branded window: Resources/dmg/background.tiff (from
# site/tools/dmg.html via site/tools/render-dmg.mjs) and Resources/dmg/DS_Store
# (Finder's window layout: size, icon size and positions, background; made
# once with Finder on a volume named "Clacktile", see docs/RELEASING.md).
make_dmg() {
    local app="$1" out="$2" stage rw mnt
    stage="$(mktemp -d build/dmg.XXXXXX)"
    ditto "$app" "$stage/Clacktile.app"
    ln -s /Applications "$stage/Applications"
    mkdir "$stage/.background"
    cp Resources/dmg/background.tiff "$stage/.background/background.tiff"
    cp Resources/dmg/DS_Store "$stage/.DS_Store"
    cp build/AppIcon.icns "$stage/.VolumeIcon.icns"
    rw="$stage.rw.dmg"
    hdiutil create -quiet -volname "Clacktile" -srcfolder "$stage" -fs HFS+ -format UDRW -ov "$rw"
    # Mounted at a private path so an open "Clacktile" volume does not clash;
    # only the volume's custom-icon flag is set here.
    mnt="$(mktemp -d build/mnt.XXXXXX)"
    hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$mnt" "$rw"
    SetFile -a C "$mnt"
    hdiutil detach -quiet "$mnt"
    rmdir "$mnt"
    rm -f "$out"
    hdiutil convert -quiet "$rw" -format UDZO -imagekey zlib-level=9 -o "$out"
    rm -rf "$stage" "$rw"
    hdiutil verify -quiet "$out" || die "$out does not verify"
    log "Made $out ($(stat -f%z "$out") bytes)"
}
DMG_ARM="build/Clacktile-Apple-Silicon.dmg"
DMG_INTEL="build/Clacktile-Intel.dmg"
make_dmg build/thin/arm64/Clacktile.app "$DMG_ARM"
make_dmg build/thin/x86_64/Clacktile.app "$DMG_INTEL"

ZIP="build/Clacktile-$TAG.zip"
rm -f build/Clacktile-*.zip
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
log "Zipped $ZIP ($(stat -f%z "$ZIP") bytes)"

# --- 5. Sign + appcast --------------------------------------------------------------
# The update zip lives on the feed release, so the release page shows only
# the DMGs (plus appcast.json, which installed copies look for there).
URL="https://github.com/$REPO/releases/download/$CHANNEL_TAG/$(basename "$ZIP")"
APPCAST="build/appcast.json"
# The private key goes from the keychain to the signer through a pipe only.
security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w \
    | swift scripts/sign-update.swift appcast "$ZIP" "$APPCAST" \
        --version "$VERSION" --build "$BUILT_BUILD" --url "$URL" \
        --public-key "$APP_PUB" --min-system "$MIN_SYSTEM" --notes "$NOTES"
SIG="$(sed -n 's/.*"ed25519" : "\([^"]*\)".*/\1/p' "$APPCAST")"
swift scripts/sign-update.swift verify "$ZIP" "$SIG" "$APP_PUB" >/dev/null \
    || die "appcast signature does not verify against the app's public key"
log "Signed; appcast:"
sed 's/^/    /' "$APPCAST"

# --- 6. Publish ---------------------------------------------------------------------
if [[ "$DRY_RUN" == 1 ]]; then
    log "Dry run complete. A real run would now execute:"
    echo "    git push $REMOTE $BRANCH $TAG"
    echo "    gh release upload $CHANNEL_TAG $ZIP --clobber   (update zip, before the feed points at it)"
    echo "    GH_TOKEN=\$(gh auth token -u $GH_USER) gh release create $TAG $DMG_ARM $DMG_INTEL $APPCAST \\"
    echo "        --repo $REPO --title \"$TITLE\" --notes \"$NOTES\"$([[ $BETA == 1 ]] && echo " --prerelease")"
    echo "    gh release upload $CHANNEL_TAG $APPCAST --clobber   (beta channel feed)"
    exit 0
fi

log "Pushing $BRANCH and $TAG to $REMOTE"
# gh is the git credential helper; GH_TOKEN makes it use the release account
# rather than whichever gh account happens to be active.
GH_TOKEN="$GH_TOKEN_VALUE" git push "$REMOTE" "$BRANCH" "$TAG"
# The feed release holds the beta feed and every update zip. The zip goes up
# first, so no feed ever points at a file that is not there yet.
if ! GH_TOKEN="$GH_TOKEN_VALUE" gh release view "$CHANNEL_TAG" --repo "$REPO" >/dev/null 2>&1; then
    GH_TOKEN="$GH_TOKEN_VALUE" gh release create "$CHANNEL_TAG" --repo "$REPO" --prerelease \
        --target "$BRANCH" --title "Update feed" \
        --notes "Files for the in-app updater. Not a release: download Clacktile from the releases above."
fi
log "Uploading the update zip to $CHANNEL_TAG"
GH_TOKEN="$GH_TOKEN_VALUE" gh release upload "$CHANNEL_TAG" "$ZIP" --repo "$REPO" --clobber

log "Creating the GitHub release"
PRE=(); [[ "$BETA" == 1 ]] && PRE=(--prerelease)
GH_TOKEN="$GH_TOKEN_VALUE" gh release create "$TAG" "$DMG_ARM" "$DMG_INTEL" "$APPCAST" \
    --repo "$REPO" --title "$TITLE" --notes "$NOTES" ${PRE[@]+"${PRE[@]}"}

# The beta channel always offers the newest build, beta or stable.
log "Updating the beta channel feed ($CHANNEL_TAG)"
GH_TOKEN="$GH_TOKEN_VALUE" gh release upload "$CHANNEL_TAG" "$APPCAST" --repo "$REPO" --clobber
if [[ "$BETA" == 1 ]]; then
    log "Released $TITLE to the beta channel."
else
    log "Released $TITLE. Installed copies will see it within a day (or via Check for Updates…)."
fi
