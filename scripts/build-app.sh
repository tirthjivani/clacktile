#!/usr/bin/env bash
# Builds build/Keyclack.app from the Swift package.
#
# Usage: scripts/build-app.sh [--universal] [--install] [--run]
#   --universal  build arm64 + x86_64 and lipo them (default: this Mac's arch)
#   --install    copy the app to /Applications (or ~/Applications if
#                /Applications is not writable)
#   --run        launch the built (or installed) app afterwards
#
# Signing: ad-hoc by default. Set KEYCLACK_SIGN_IDENTITY to a code-signing
# identity (e.g. a self-signed "Keyclack Dev" certificate) to keep a stable
# identity across rebuilds - macOS ties the Input Monitoring grant to it, and
# an ad-hoc signature changes with every build.
#
# Needs only the Command Line Tools (no Xcode).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

UNIVERSAL=0
INSTALL=0
RUN=0
for arg in "$@"; do
    case "$arg" in
        --universal) UNIVERSAL=1 ;;
        --install) INSTALL=1 ;;
        --run) RUN=1 ;;
        -h|--help)
            sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg (see --help)" >&2
            exit 64
            ;;
    esac
done

BUNDLE_ID="dev.keyclack.Keyclack"
PRODUCT="Keyclack"
BUILD_DIR="$ROOT/build"
APP="$BUILD_DIR/$PRODUCT.app"
SIGN_IDENTITY="${KEYCLACK_SIGN_IDENTITY:--}"

log() { printf '==> %s\n' "$*"; }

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
        slices+=("$bin_path/$PRODUCT")
    done
    lipo -create "${slices[@]}" -output "$BINARY"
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
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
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
# Hardened runtime (--options runtime) needs no entitlements here: Input
# Monitoring is a TCC grant, and audio output is not restricted.
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    log "Signing ad-hoc (set KEYCLACK_SIGN_IDENTITY for a stable identity)"
else
    log "Signing with identity: $SIGN_IDENTITY"
fi
codesign --force --sign "$SIGN_IDENTITY" --options runtime --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict --verbose=2 "$APP"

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
echo "Built:  $FINAL"
echo "Binary: $SIZE_HUMAN ($SIZE_BYTES bytes, $(lipo -archs "$FINAL/Contents/MacOS/$PRODUCT"))"

if [[ "$RUN" == 1 ]]; then
    [[ "$INSTALL" == 1 ]] || quit_running
    log "Launching $FINAL"
    open "$FINAL"
fi
