#!/bin/bash
# Creates the self-signed "DuoDisplay Local Signing" certificate that build.sh uses when present,
# in its own keychain (see README, "Signing"). With a stable certificate macOS keeps DuoDisplay's
# permissions across rebuilds, and fork builds can update themselves (the updater only accepts
# updates signed with the same certificate). Run once; keep the keychain to keep the identity.
set -euo pipefail

KEYCHAIN="$HOME/Library/Keychains/duodisplay-signing.keychain-db"
PW_DIR="$HOME/Library/Application Support/DuoDisplay"
PW_FILE="$PW_DIR/signing-keychain-password"
NAME="DuoDisplay Local Signing"

if [[ -f "$KEYCHAIN" ]]; then
    echo "Keychain already exists: $KEYCHAIN (delete it first to start over)"
    exit 0
fi

mkdir -p "$PW_DIR"
umask 077
openssl rand -hex 24 > "$PW_FILE"
PW="$(cat "$PW_FILE")"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<EOF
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
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
P12_PW="$(openssl rand -hex 12)"
# -legacy: macOS' security tool cannot read OpenSSL 3's default PKCS#12 encryption.
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -out "$TMP/id.p12" -passout "pass:$P12_PW" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -out "$TMP/id.p12" -passout "pass:$P12_PW"

security create-keychain -p "$PW" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"   # no auto-lock timeout
security unlock-keychain -p "$PW" "$KEYCHAIN"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$P12_PW" -T /usr/bin/codesign -f pkcs12
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KEYCHAIN" >/dev/null

echo "Created \"$NAME\" in $KEYCHAIN"
openssl x509 -in "$TMP/cert.pem" -noout -fingerprint -sha1
