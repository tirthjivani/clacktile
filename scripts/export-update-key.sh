#!/usr/bin/env bash
# How to back up (and restore) the Ed25519 key that signs Clacktile updates.
#
# Usage: scripts/export-update-key.sh            print the instructions
#        scripts/export-update-key.sh --check    also confirm the key is in
#                                                the keychain and matches the app
#
# This script never prints the private key itself. Why the backup matters:
# every installed copy of Clacktile trusts exactly one public key, compiled into
# Sources/ClacktileCore/Update/UpdateConfig.swift. If the private key is lost,
# installed copies can never verify another update - their users would have to
# download a new build by hand.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE="dev.clacktile.update-signing"
ACCOUNT="ed25519-private"
APP_PUB="$(sed -n 's/.*publicKeyBase64 = "\([^"]*\)".*/\1/p' "$ROOT/Sources/ClacktileCore/Update/UpdateConfig.swift")"

if [[ "${1:-}" == "--check" ]]; then
    if ! security find-generic-password -s "$SERVICE" -a "$ACCOUNT" >/dev/null 2>&1; then
        echo "No update-signing key in the login keychain ($SERVICE / $ACCOUNT)." >&2
        echo "Restore it from your backup (see below) or, for a brand-new project, run scripts/generate-update-key.sh." >&2
        exit 1
    fi
    KEY_PUB="$(security find-generic-password -s "$SERVICE" -a "$ACCOUNT" -w \
        | swift "$ROOT/scripts/sign-update.swift" public)"
    if [[ "$KEY_PUB" == "$APP_PUB" ]]; then
        echo "OK: the keychain key matches the public key compiled into the app ($APP_PUB)."
    else
        echo "MISMATCH: keychain public key $KEY_PUB, app expects $APP_PUB." >&2
        exit 1
    fi
    echo
fi

cat <<EOF
Clacktile update-signing key
===========================
Location : login keychain, generic password
           service "$SERVICE", account "$ACCOUNT"
Format   : base64 of the 32-byte raw Ed25519 private key
App trusts public key: $APP_PUB

Back it up (do this once, now):

  1. Copy the value straight into your password manager (nothing is shown
     on screen; it goes to the clipboard):

       security find-generic-password -s $SERVICE -a $ACCOUNT -w | pbcopy

     Paste it into a new secure note named "Clacktile update signing key",
     then clear the clipboard:  pbcopy < /dev/null

  2. Or keep a second copy in another keychain you back up, e.g. iCloud
     Keychain: open Keychain Access, find "Clacktile update signing key
     (Ed25519)" in the login keychain, and drag it to the iCloud keychain.

Restore on a new Mac (paste the value when asked; it is not echoed):

  read -rs KEY && printf 'add-generic-password -U -s $SERVICE -a $ACCOUNT -l "Clacktile update signing key (Ed25519)" -w %s\\n' "\$KEY" | security -i; unset KEY
  scripts/export-update-key.sh --check

Never commit the key, paste it into an issue/chat, or store it in the repo.
If it leaks, anyone can sign updates your users will accept: generate a new
key (scripts/generate-update-key.sh --force), ship a release with the new
public key signed by the OLD key, then retire the old one.
EOF
