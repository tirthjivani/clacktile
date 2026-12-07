#!/usr/bin/env bash
# Builds build/Clacktile.app from the Swift package.
#
# Usage: scripts/build-app.sh [--universal | --arch arm64|x86_64] [--install] [--run]
#   --universal  build arm64 + x86_64 and lipo them (default: this Mac's arch)
#   --arch A     build for one architecture (arm64 = Apple silicon, x86_64 = Intel)
#   --install    copy the app to /Applications (or ~/Applications if
#                /Applications is not writable)
#   --run        launch the built (or installed) app afterwards
#
# Version: CFBundleShortVersionString comes from the VERSION file, and
# CFBundleVersion (the build number the updater compares) is
# `git rev-list --count HEAD`. CLACKTILE_VERSION / CLACKTILE_BUILD_NUMBER
# override both (scripts/release.sh --dry-run uses that).
#
# Signing identity, first match wins:
#   1. $CLACKTILE_SIGN_IDENTITY (a name or SHA-1 from
#      `security find-identity -v -p codesigning`; "-" forces ad-hoc);
#   2. the first "Developer ID Application:" identity (paid program);
#   3. the first "Apple Development:" identity (free, from Xcode > Settings >
#      Accounts with your Apple ID);
#   4. the self-signed "Clacktile Code Signing" identity in the login keychain
#      (free, no Apple account; see docs/RELEASING.md). Not trusted by macOS,
#      so it is looked up without -v, but its certificate gives every build the
#      same designated requirement, so Input Monitoring survives updates;
#   5. ad-hoc, with a warning: macOS then treats every build as a new app and
#      Input Monitoring has to be granted again after each update.
#
# Needs only the Command Line Tools (no Xcode).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

UNIVERSAL=0
ARCH=""
INSTALL=0
RUN=0
want_arch=0
for arg in "$@"; do
    if [[ "$want_arch" == 1 ]]; then ARCH="$arg"; want_arch=0; continue; fi
    case "$arg" in
        --universal) UNIVERSAL=1 ;;
        --arch) want_arch=1 ;;
        --arch=*) ARCH="${arg#--arch=}" ;;
        --install) INSTALL=1 ;;
        --run) RUN=1 ;;
        -h|--help)
            sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg (see --help)" >&2
            exit 64
            ;;
    esac
done
if [[ "$want_arch" == 1 ]]; then echo "error: --arch needs arm64 or x86_64" >&2; exit 64; fi
case "$ARCH" in
    ""|arm64|x86_64) ;;
    *) echo "error: --arch must be arm64 or x86_64 (got '$ARCH')" >&2; exit 64 ;;
esac
if [[ -n "$ARCH" && "$UNIVERSAL" == 1 ]]; then echo "error: use --universal or --arch, not both" >&2; exit 64; fi

BUNDLE_ID="dev.clacktile.Clacktile"
PRODUCT="Clacktile"
BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/$PRODUCT.app"
# Optional: a substring of identity names that must never sign Clacktile, e.g.
# an employer's certificate that happens to be in this keychain. Set it in your
# shell profile; automatic selection only ever picks "Developer ID Application:"
# or "Apple Development:" identities anyway.
FORBIDDEN_IDENTITY_PATTERN="${CLACKTILE_FORBIDDEN_IDENTITY:-}"

log() { printf '==> %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# --- 0. Version -----------------------------------------------------------------
VERSION="${CLACKTILE_VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null || true)}"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || die "VERSION must look like 1.2.3 (got '$VERSION')"
if [[ -n "${CLACKTILE_BUILD_NUMBER:-}" ]]; then
    BUILD_NUMBER="$CLACKTILE_BUILD_NUMBER"
elif BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null)"; then
    :
else
    warn "not a git checkout; using build number 1 (updates compare build numbers)"
    BUILD_NUMBER=1
fi
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ && "$BUILD_NUMBER" -gt 0 ]] || die "bad build number '$BUILD_NUMBER'"
log "Clacktile $VERSION (build $BUILD_NUMBER)"

# --- 0b. Signing identity ---------------------------------------------------------
IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
# Includes untrusted identities: the self-signed one is never "valid".
ALL_IDENTITIES="$(security find-identity -p codesigning 2>/dev/null || true)"
SELF_SIGNED_NAME="Clacktile Code Signing"

# Prints the quoted name for an identity given by name or SHA-1, if known.
identity_name() {
    local want="$1"
    printf '%s\n' "$ALL_IDENTITIES" | awk -v w="$want" '
        /^[[:space:]]*[0-9]+\)/ {
            hash = $2
            name = $0; sub(/^[^"]*"/, "", name); sub(/"[^"]*$/, "", name)
            if (toupper(hash) == toupper(w) || name == w) { print name; exit }
        }'
}

# Prints "<sha1>\t<name>" for the first identity whose name starts with $1,
# skipping forbidden ones.
first_identity() {
    local prefix="$1"
    printf '%s\n' "$IDENTITIES" | awk -v p="$prefix" -v bad="$FORBIDDEN_IDENTITY_PATTERN" '
        /^[[:space:]]*[0-9]+\)/ {
            hash = $2
            name = $0; sub(/^[^"]*"/, "", name); sub(/"[^"]*$/, "", name)
            if (index(name, p) == 1 && (bad == "" || index(name, bad) == 0)) { printf "%s\t%s\n", hash, name; exit }
        }'
}

SIGN_IDENTITY="-"
SIGN_NAME="ad-hoc"
if [[ -n "${CLACKTILE_SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$CLACKTILE_SIGN_IDENTITY"
    if [[ "$SIGN_IDENTITY" != "-" ]]; then
        SIGN_NAME="$(identity_name "$SIGN_IDENTITY")"
        [[ -n "$SIGN_NAME" ]] || SIGN_NAME="$SIGN_IDENTITY"
    fi
else
    for prefix in "Developer ID Application:" "Apple Development:"; do
        found="$(first_identity "$prefix")"
        if [[ -n "$found" ]]; then
            SIGN_IDENTITY="${found%%$'\t'*}"
            SIGN_NAME="${found#*$'\t'}"
            break
        fi
    done
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        # Exact name, from the full list (this one is self-signed, so never "valid").
        found="$(printf '%s\n' "$ALL_IDENTITIES" | awk -v n="$SELF_SIGNED_NAME" '
            /^[[:space:]]*[0-9]+\)/ {
                hash = $2
                name = $0; sub(/^[^"]*"/, "", name); sub(/"[^"]*$/, "", name)
                if (name == n) { print hash; exit }
            }')"
        if [[ -n "$found" ]]; then
            SIGN_IDENTITY="$found"
            SIGN_NAME="$SELF_SIGNED_NAME"
        fi
    fi
fi
if [[ -n "$FORBIDDEN_IDENTITY_PATTERN" && "$SIGN_NAME $SIGN_IDENTITY" == *"$FORBIDDEN_IDENTITY_PATTERN"* ]]; then
    die "refusing to sign with '$SIGN_NAME': it matches CLACKTILE_FORBIDDEN_IDENTITY"
fi

# --- 1. Compile ---------------------------------------------------------------
# A universal build is two single-arch builds glued with lipo. (`swift build
# --arch a --arch b` would route through XCBuild, which needs full Xcode.)
mkdir -p "$BUILD_DIR"
BINARY="$BUILD_DIR/$PRODUCT.bin"
if [[ "$UNIVERSAL" == 1 ]]; then
    slices=()
    for arch in arm64 x86_64; do
        triple="$arch-apple-macosx13.0"
        log "swift build -c release --product $PRODUCT --triple $triple"
        swift build -c release --product "$PRODUCT" --triple "$triple"
        bin_path="$(swift build -c release --product "$PRODUCT" --triple "$triple" --show-bin-path)"
        # Copied out at once: newer SwiftPM puts every triple's product at the
        # same path, so the next build would overwrite this slice.
        cp "$bin_path/$PRODUCT" "$BUILD_DIR/$PRODUCT.$arch"
        slices+=("$BUILD_DIR/$PRODUCT.$arch")
    done
    lipo -create "${slices[@]}" -output "$BINARY"
    rm -f "${slices[@]}"
elif [[ -n "$ARCH" ]]; then
    triple="$ARCH-apple-macosx13.0"
    log "swift build -c release --product $PRODUCT --triple $triple"
    swift build -c release --product "$PRODUCT" --triple "$triple"
    bin_path="$(swift build -c release --product "$PRODUCT" --triple "$triple" --show-bin-path)"
    cp "$bin_path/$PRODUCT" "$BINARY"
else
    log "swift build -c release --product $PRODUCT"
    swift build -c release --product "$PRODUCT"
    bin_path="$(swift build -c release --product "$PRODUCT" --show-bin-path)"
    cp "$bin_path/$PRODUCT" "$BINARY"
fi

# --- 2. Icon ------------------------------------------------------------------
ICNS="$BUILD_DIR/AppIcon.icns"
if [[ ! -f "$ICNS" ]]; then
    log "Rendering app icon"
    swift "$ROOT/scripts/make-icon.swift" "$BUILD_DIR" >/dev/null
fi

# --- 3. Assemble the bundle ---------------------------------------------------
log "Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
# Built-in presets made from real recordings (see Resources/Sounds/*/CREDITS.md).
if [[ -d "$ROOT/Resources/Sounds" ]]; then
    ditto "$ROOT/Resources/Sounds" "$APP/Contents/Resources/Sounds"
fi
mv "$BINARY" "$APP/Contents/MacOS/$PRODUCT"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# --- 4. Debug symbols, then strip -----------------------------------------------
# Keep a dSYM next to the app so crash reports from the stripped binary can
# still be symbolicated.
#
# `strip -S -x` removes debug-map entries and local symbols only. That is safe
# for a Swift executable: Swift's runtime metadata and reflection live in
# __swift5_* sections, not in the symbol table, and nothing looks up this
# binary's symbols dynamically (no plugins, no dlsym). Global symbols are
# kept, so it is not the aggressive `strip -rSTx` used for dylibs, which buys
# little here. Stripping must happen before signing: it rewrites the file.
EXE="$APP/Contents/MacOS/$PRODUCT"
rm -rf "$BUILD_DIR/$PRODUCT.app.dSYM"
if xcrun -f dsymutil >/dev/null 2>&1; then
    xcrun dsymutil "$EXE" -o "$BUILD_DIR/$PRODUCT.app.dSYM" 2>/dev/null \
        || echo "warning: dsymutil failed; continuing without a dSYM" >&2
fi
xcrun strip -S -x "$EXE"

# --- 5. Sign ------------------------------------------------------------------
# Real identity: hardened runtime (no entitlements needed: Input Monitoring is
# a TCC grant and audio output is unrestricted).
#  * Developer ID: secure timestamp (--timestamp), which notarization needs;
#    it contacts Apple's timestamp server, so it needs the network.
#  * Apple Development: --timestamp=none. A development signature is only
#    for your own Macs, never notarized, so a timestamp adds nothing - and
#    leaving it out keeps offline builds from failing.
# Ad-hoc: no identity, so no hardened runtime or timestamp either.
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    warn "no signing identity found: signing AD-HOC."
    warn "macOS will treat every build/update as a new app, so Input Monitoring must be"
    warn "re-granted after each update. Fix: create the self-signed '$SELF_SIGNED_NAME'"
    warn "certificate (docs/RELEASING.md) or an Apple Development certificate, then rebuild."
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
else
    if [[ "$SIGN_NAME" == "Developer ID Application:"* ]]; then
        TIMESTAMP="--timestamp"
    else
        TIMESTAMP="--timestamp=none"
    fi
    log "Signing with: $SIGN_NAME ($TIMESTAMP)"
    codesign --force --sign "$SIGN_IDENTITY" --options runtime "$TIMESTAMP" \
        --identifier "$BUNDLE_ID" "$APP"
fi
codesign --verify --strict --verbose=2 "$APP"
SIGN_INFO="$(codesign -dvv "$APP" 2>&1 || true)"
printf '%s\n' "$SIGN_INFO" | grep -E '^(Identifier|Authority|TeamIdentifier|Signature|CDHash)=' | sed 's/^/    /' || true

FINAL="$APP"

# --- 6. Install ---------------------------------------------------------------
quit_running() {
    # A running copy keeps the old binary mapped and would just be activated
    # by `open`, so stop it first. SIGTERM lets AppKit tear down cleanly.
    if pgrep -x "$PRODUCT" >/dev/null 2>&1; then
        log "Quitting the running $PRODUCT"
        pkill -TERM -x "$PRODUCT" || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            pgrep -x "$PRODUCT" >/dev/null 2>&1 || break
            sleep 0.2
        done
    fi
}

if [[ "$INSTALL" == 1 ]]; then
    if [[ -w /Applications ]]; then
        DEST_DIR="/Applications"
    else
        DEST_DIR="$HOME/Applications"
        mkdir -p "$DEST_DIR"
    fi
    quit_running
    log "Installing to $DEST_DIR"
    rm -rf "$DEST_DIR/$PRODUCT.app"
    # ditto preserves the signature's extended attributes and symlinks.
    ditto "$APP" "$DEST_DIR/$PRODUCT.app"
    FINAL="$DEST_DIR/$PRODUCT.app"
fi

# --- 7. Report / run ----------------------------------------------------------
SIZE_BYTES="$(stat -f%z "$FINAL/Contents/MacOS/$PRODUCT")"
SIZE_HUMAN="$(du -h "$FINAL/Contents/MacOS/$PRODUCT" | cut -f1 | tr -d ' ')"
echo
echo "Built:   $FINAL"
echo "Version: $VERSION (build $BUILD_NUMBER)"
echo "Signed:  $SIGN_NAME"
echo "Binary:  $SIZE_HUMAN ($SIZE_BYTES bytes, $(lipo -archs "$FINAL/Contents/MacOS/$PRODUCT"))"

if [[ "$RUN" == 1 ]]; then
    [[ "$INSTALL" == 1 ]] || quit_running
    log "Launching $FINAL"
    open "$FINAL"
fi
