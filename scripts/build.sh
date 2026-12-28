#!/bin/zsh
# Builds Mirrorcord (Release) for macOS 13+ on this Mac and writes build/Mirrorcord.app.
#
#   scripts/build.sh                        # signs with the "Mirrorcord" certificate from scripts/make-signing-cert.sh,
#                                           # or ad-hoc if this Mac doesn't have it
#   SIGN_IDENTITY="-" scripts/build.sh      # force ad-hoc signing
#   SIGN_IDENTITY="<name>" scripts/build.sh # sign with another certificate in your login keychain
#
# A stable signing identity matters: macOS remembers the Camera and Microphone permission per signature. With ad-hoc
# signing every rebuild looks like a new app and asks again. Your own "Apple Development" or "Developer ID" certificate
# would carry your name into the app, so the script never picks one by itself.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
OUT="$ROOT/build"
DERIVED="$OUT/DerivedData"

SIGNING_DIR="${MIRRORCORD_SIGNING_DIR:-$HOME/Library/Application Support/Mirrorcord-signing}"
SIGNING_KEYCHAIN="$SIGNING_DIR/mirrorcord-signing.keychain-db"
USE_SIGNING_KEYCHAIN=""
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  if [[ -f "$SIGNING_KEYCHAIN" && -f "$SIGNING_DIR/keychain-password" ]]; then
    SIGN_IDENTITY="Mirrorcord"
    USE_SIGNING_KEYCHAIN=1
  else
    SIGN_IDENTITY="-"
  fi
fi

if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --quiet >/dev/null
fi

echo "==> Building Mirrorcord (Release)"
xcodebuild -project Mirrorcord.xcodeproj -scheme Mirrorcord -configuration Release \
  -derivedDataPath "$DERIVED" build CODE_SIGNING_ALLOWED=NO -quiet \
  SWIFT_OPTIMIZATION_LEVEL='-O' SWIFT_COMPILATION_MODE='wholemodule'   # guarantee an optimized build even without xcodegen

rm -rf "$OUT/Mirrorcord.app"
ditto "$DERIVED/Build/Products/Release/Mirrorcord.app" "$OUT/Mirrorcord.app"
strip -S "$OUT/Mirrorcord.app/Contents/MacOS/Mirrorcord"   # debug entries: they hold the paths of this Mac's folders

sign() {
  codesign --force --options runtime --timestamp=none \
    --entitlements Mirrorcord/Mirrorcord.entitlements \
    --sign "$1" "$OUT/Mirrorcord.app"
}

# The "Mirrorcord" certificate lives in a keychain of its own, unlocked with the password stored beside it, so
# signing never shows a prompt. codesign looks for identities only in the keychain search list: the keychain joins it
# for the signature, and the list is put back afterwards.
sign_with_keychain() {
  security unlock-keychain -p "$(<"$SIGNING_DIR/keychain-password")" "$SIGNING_KEYCHAIN"
  local -a original
  original=("${(@f)$(security list-keychains -d user | sed -E 's/^[[:space:]]*"(.*)"$/\1/')}")
  security list-keychains -d user -s "${original[@]}" "$SIGNING_KEYCHAIN"
  local result=0
  sign "$SIGN_IDENTITY" || result=$?
  security list-keychains -d user -s "${original[@]}"
  return $result
}

echo "==> Signing with: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  sign -
elif [[ -n "$USE_SIGNING_KEYCHAIN" ]]; then
  sign_with_keychain
else
  # The first time, macOS asks (in a keychain window) whether codesign may use your certificate's key:
  # type your Mac login password and click "Always Allow". If nobody answers within 60 s, fall back to ad-hoc.
  codesign --force --options runtime --timestamp=none \
    --entitlements Mirrorcord/Mirrorcord.entitlements \
    --sign "$SIGN_IDENTITY" "$OUT/Mirrorcord.app" &
  SIGN_PID=$!
  for _ in {1..60}; do kill -0 $SIGN_PID 2>/dev/null || break; sleep 1; done
  if kill -0 $SIGN_PID 2>/dev/null; then
    kill $SIGN_PID 2>/dev/null || true
    wait $SIGN_PID 2>/dev/null || true
    echo "!!  The keychain did not answer (a password prompt is probably waiting on screen)."
    echo "!!  Signed ad-hoc instead. To use your certificate, run scripts/build.sh again and click \"Always Allow\"."
    find "$OUT/Mirrorcord.app" -name '*.cstemp' -delete   # leftovers from the interrupted codesign
    sign -
  elif ! wait $SIGN_PID; then
    echo "!!  Signing with $SIGN_IDENTITY failed; signing ad-hoc instead."
    sign -
  fi
fi
codesign --verify --strict --verbose=1 "$OUT/Mirrorcord.app"
codesign -dvv "$OUT/Mirrorcord.app" 2>&1 | grep -E '^(Authority|Signature)=' | head -1 || true

echo "Done: $OUT/Mirrorcord.app"
