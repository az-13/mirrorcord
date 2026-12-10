#!/bin/zsh
# Makes the self-signed "Mirrorcord" code-signing certificate that scripts/build.sh signs with. Run it once per Mac.
#
#   scripts/make-signing-cert.sh            # certificate named "Mirrorcord"
#
# Why: macOS remembers the Camera and Microphone permission per signature. An ad-hoc signature changes with every
# build, so every update asked again. A build signed with this certificate keeps the same identity ("certificate leaf"
# in its designated requirement), so the permission carries over to the next version.
#
# The certificate holds no personal details (only the name "Mirrorcord") and Apple never sees it. It isn't a
# Developer ID, so the first launch of a downloaded copy still needs System Settings > Privacy & Security > Open Anyway.
#
# It lives in a keychain of its own, outside the login keychain, unlocked with a random password stored next to it:
#   ~/Library/Application Support/Mirrorcord-signing/
# Back that folder up. With a new certificate, everyone's Mac asks for Camera and Microphone once more.
set -euo pipefail
DIR="${MIRRORCORD_SIGNING_DIR:-$HOME/Library/Application Support/Mirrorcord-signing}"
KEYCHAIN="$DIR/mirrorcord-signing.keychain-db"
NAME="Mirrorcord"

if [[ -e "$KEYCHAIN" ]]; then
  echo "A signing keychain already exists at $KEYCHAIN. Keep it: a new certificate makes everyone allow Camera again." >&2
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$DIR"
chmod 700 "$DIR"

cat > "$WORK/cert.cfg" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF
/usr/bin/openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 7300 -config "$WORK/cert.cfg" \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
# security won't import a PKCS#12 file without a password, so this one only carries the key into the keychain.
TRANSFER=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$NAME" \
  -out "$WORK/identity.p12" -passout "pass:$TRANSFER"

(umask 077; /usr/bin/openssl rand -hex 24 > "$DIR/keychain-password")
PASSWORD=$(<"$DIR/keychain-password")
security create-keychain -p "$PASSWORD" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"            # no auto-lock
security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$TRANSFER" -T /usr/bin/codesign >/dev/null
# Lets codesign use the key without asking.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null

security find-identity -p codesigning "$KEYCHAIN" | grep "\"$NAME\""
echo "Done. scripts/build.sh now signs with \"$NAME\". Back up: $DIR"
