#!/bin/bash
# Builds the styled installer disk image, Mirrorcord-<version>.dmg:
#   a branded background, "drag into Applications" arrow, fixed icon spots and the Mirrorcord disk icon.
# Usage: scripts/make-dmg.sh [path/to/Mirrorcord.app] [output folder]
#   defaults: build/Mirrorcord.app and build/
# Finder is the only thing that can save a window's layout, so this asks Finder to arrange it (AppleScript).
# The first run, macOS asks whether your terminal may control Finder: click OK.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/Mirrorcord.app}"
OUT="${2:-$ROOT/build}"
VOL="Mirrorcord"
MNT="/Volumes/$VOL"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$OUT/Mirrorcord-$VERSION.dmg"
WORK="$(mktemp -d)"
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true; rm -rf "$WORK"' EXIT

if [ -d "$MNT" ]; then echo "A disk named \"$VOL\" is mounted. Eject it first." >&2; exit 1; fi
mkdir -p "$OUT"

echo "Drawing the background..."
swift "$ROOT/scripts/dmg_background.swift" "$WORK" >/dev/null
mkdir -p "$WORK/stage/.background"
tiffutil -cathidpicheck "$WORK/background.png" "$WORK/background@2x.png" -out "$WORK/stage/.background/background.tiff" >/dev/null 2>&1
ditto "$APP" "$WORK/stage/Mirrorcord.app"
ln -s /Applications "$WORK/stage/Applications"

echo "Making a writable image..."
SIZE=$(( $(du -sm "$WORK/stage" | cut -f1) + 20 ))
hdiutil create -quiet -srcfolder "$WORK/stage" -volname "$VOL" -fs HFS+ -format UDRW -size "${SIZE}m" -ov "$WORK/rw.dmg"
hdiutil attach -quiet -readwrite -noverify -noautoopen "$WORK/rw.dmg"

echo "Arranging the window in Finder..."
osascript <<EOF
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 900, 588}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 128
    set text size of opts to 13
    set label position of opts to bottom
    set shows item info of opts to false
    set shows icon preview of opts to false
    set background picture of opts to file ".background:background.tiff"
    set position of item "Mirrorcord.app" of container window to {180, 205}
    set position of item "Applications" of container window to {520, 205}
    update without registering applications
    delay 1
    close
  end tell
end tell
EOF
for _ in $(seq 1 40); do [ -f "$MNT/.DS_Store" ] && break; /bin/sleep 0.25; done
[ -f "$MNT/.DS_Store" ] || { echo "Finder didn't save the layout." >&2; exit 1; }

# The disk's own icon. Added after Finder is done: Finder deletes a .VolumeIcon.icns that is there while it works.
cp "$APP/Contents/Resources/AppIcon.icns" "$MNT/.VolumeIcon.icns"
SetFile -a C "$MNT"

rm -rf "$MNT/.fseventsd"
chmod -Rf go-w "$MNT" || true
sync
hdiutil detach -quiet "$MNT" || { /bin/sleep 2; hdiutil detach -quiet -force "$MNT"; }

echo "Compressing..."
rm -f "$DMG"
hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG"
echo "Done: $DMG"
shasum -a 256 "$DMG"
