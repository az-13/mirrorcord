#!/bin/zsh
# Builds Mirrorcord (Release) for macOS 13+ on this Mac and writes build/Mirrorcord.app.
#
#   scripts/build.sh                        # signs with your first "Apple Development" identity, or ad-hoc if none
#   SIGN_IDENTITY="-" scripts/build.sh      # force ad-hoc signing
#
# A stable signing identity matters: macOS remembers the Camera permission per signature. With ad-hoc signing every
# rebuild looks like a new app and asks again.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
OUT="$ROOT/build"
DERIVED="$OUT/DerivedData"

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning | sed -nE 's/.*"(Apple Development: [^"]+)".*/\1/p' | head -1)
  [[ -z "$SIGN_IDENTITY" ]] && SIGN_IDENTITY="-"
fi

if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate --quiet >/dev/null
fi

echo "==> Building Mirrorcord (Release)"
xcodebuild -project Mirrorcord.xcodeproj -scheme Mirrorcord -configuration Release \
  -derivedDataPath "$DERIVED" build CODE_SIGNING_ALLOWED=NO -quiet

rm -rf "$OUT/Mirrorcord.app"
ditto "$DERIVED/Build/Products/Release/Mirrorcord.app" "$OUT/Mirrorcord.app"

sign() {
  codesign --force --options runtime --timestamp=none \
    --entitlements Mirrorcord/Mirrorcord.entitlements \
    --sign "$1" "$OUT/Mirrorcord.app"
}

echo "==> Signing with: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  sign -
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
