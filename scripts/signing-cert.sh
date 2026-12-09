#!/bin/sh
# The self-signed certificate Lite is code-signed with, kept in the login keychain.
#
#   scripts/signing-cert.sh create   make it (once) and import it
#   scripts/signing-cert.sh check    exit 0 if it's there
#
# Why: macOS keeps privacy permissions (Documents, Downloads, Full Disk Access…) per app
# *signature*. An ad-hoc signature is a hash of the exact build, so every rebuild and every
# update looked like a new app and lost them. Signed with this certificate, every build has
# the same identity and keeps them. `make` uses it automatically when it's present.
#
# It doesn't need to be trusted: codesign signs with it as is, and macOS compares the
# certificate's hash (the designated requirement is `certificate leaf = H"…"`), not its trust.
# So there's no password prompt and no change to trust settings. Gatekeeper is unaffected
# (it would need an Apple Developer ID).
#
# Back it up (Keychain Access → My Certificates → "Lite Signing" → Export). Losing it means
# approving folder access once more with a new one; releases need it (scripts/release.sh).
set -eu

NAME="Lite Signing"
KEYCHAIN="${LITE_SIGNING_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

fail() { echo "signing-cert: $*" >&2; exit 1; }

present() {
    security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"$NAME\""
}

case "${1:-}" in
check)
    present || fail "no \"$NAME\" certificate with its private key (run: $0 create)"
    ;;
create)
    security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1 &&
        fail "\"$NAME\" is already in the keychain"

    DIR=$(mktemp -d -t lite-signing)
    trap 'rm -rf "$DIR"' EXIT
    cat > "$DIR/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
    # 20 years: codesign won't sign with an expired certificate, and a new one means
    # approving privacy prompts again.
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$DIR/cert.conf" \
        -keyout "$DIR/key.pem" -out "$DIR/cert.pem" 2>/dev/null || fail "openssl couldn't make the certificate"
    # A one-time password for the .p12 (security import requires one); never shown.
    PASS=$(/usr/bin/openssl rand -hex 16)
    /usr/bin/openssl pkcs12 -export -name "$NAME" -inkey "$DIR/key.pem" -in "$DIR/cert.pem" \
        -out "$DIR/identity.p12" -passout "pass:$PASS" 2>/dev/null || fail "openssl couldn't pack the identity"
    # -T: codesign may use the private key (macOS may still ask once: choose Always Allow).
    security import "$DIR/identity.p12" -k "$KEYCHAIN" -f pkcs12 -P "$PASS" -T /usr/bin/codesign >/dev/null ||
        fail "couldn't import into $KEYCHAIN"
    present || fail "imported, but codesign can't find it in $KEYCHAIN"
    echo "Imported \"$NAME\" into $KEYCHAIN. \`make\` now signs with it."
    echo "Back it up: Keychain Access → My Certificates → \"$NAME\" → Export."
    ;;
*)
    echo "usage: $0 create | check" >&2
    exit 2
    ;;
esac
