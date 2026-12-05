#!/usr/bin/env bash
# Creates the Ed25519 key pair that signs Clacktile updates.
#
# Usage: scripts/generate-update-key.sh [--force]
#
# The PRIVATE key goes straight into your login keychain as a generic password
#   service: dev.clacktile.update-signing
#   account: ed25519-private
#   value:   base64 of the 32-byte raw key
# and is never printed or written to disk. The PUBLIC key is printed; paste it
# into Sources/ClacktileCore/Update/UpdateConfig.swift (publicKeyBase64).
#
# Run this ONCE. Every installed copy of Clacktile trusts only the public key
# it was built with, so replacing the key means copies already out there can
# no longer verify (and will refuse) new updates. --force overwrites an
# existing key anyway. Back the key up with scripts/export-update-key.sh.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE="dev.clacktile.update-signing"
ACCOUNT="ed25519-private"

FORCE=0
case "${1:-}" in
    --force) FORCE=1 ;;
    "") ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "error: unknown option: $1" >&2; exit 64 ;;
esac

if security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
    if [[ "$FORCE" != 1 ]]; then
        echo "An update-signing key already exists in your keychain ($SERVICE / $ACCOUNT)." >&2
        echo "Its public key is:" >&2
        security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w \
            | swift "$ROOT/scripts/sign-update.swift" public
        echo "Refusing to replace it (that would orphan installed copies). Use --force if you really mean to." >&2
        exit 1
    fi
fi

# Generate, then hand the key to `security` on its standard input (its
# interactive mode reads commands from stdin), so the secret never appears in
# argv / `ps`. -U updates an existing item in place.
PRIV="$(swift "$ROOT/scripts/sign-update.swift" generate)"
printf 'add-generic-password -U -s %s -a %s -l "Clacktile update signing key (Ed25519)" -j "Signs Clacktile release zips. Losing it means installed copies cannot verify future updates." -w %s\n' \
    "$SERVICE" "$ACCOUNT" "$PRIV" | security -i
unset PRIV

PUB="$(security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w \
    | swift "$ROOT/scripts/sign-update.swift" public)"
echo "Stored the private key in the login keychain ($SERVICE / $ACCOUNT)."
echo "Public key (put this in Sources/ClacktileCore/Update/UpdateConfig.swift):"
echo "$PUB"
