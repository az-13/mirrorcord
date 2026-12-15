#!/bin/zsh
# Put the Wi-Fi test in one folder you can double-click from: the viewer (compiled here), the Wi-Fi script and the
# launcher. Usage: ./make-kit.sh [folder, default ~/Mirrorcord Wi-Fi Test; not the Desktop, which macOS guards]
set -e
HERE=${0:A:h}
DEST=${1:-"$HOME/Mirrorcord Wi-Fi Test"}
mkdir -p "$DEST"
swiftc -O -o "$DEST/Wi-Fi Mirror" "$HERE/wviewer.swift" 2>/dev/null
cp "$HERE/wifi_stream.py" "$DEST/wifi_stream.py"
cp "$HERE/start-wifi-test.command" "$DEST/Start Wi-Fi Test.command"
chmod +x "$DEST/Start Wi-Fi Test.command"
cat > "$DEST/How to use.txt" <<'TXT'
iPhone over Wi-Fi: a test of wireless mirroring for Mirrorcord

Start: double-click "Start Wi-Fi Test". A Terminal window shows what is happening, and the phone appears in its own
window. The first time, macOS may ask whether Terminal can open it: choose Open.

Before you start: the iPhone and this Mac must be on the same Wi-Fi, and the iPhone unlocked at least once since
it last restarted. No cable needed.

AirDrop radio: the test asks whether to switch off the Mac's AirDrop radio while it runs (this makes the video
smooth; it needs your Mac password). AirDrop, Handoff and Sidecar pause until you close the test.

Using the phone:
  Click                  tap
  Click and drag         swipe
  Two-finger scroll      scroll
  Type                   types on the phone, when a text field is selected
  Shift-Command-H        Home        (Phone menu)
  Shift-Command-A        App Switcher
  Command-L              Lock / Wake
  Command-Up / Down      Volume

The phone's screen stays on while the test runs, so it uses more battery than usual.

Stop: close the phone window. The AirDrop radio comes back on by itself within a few seconds.
TXT
print "Kit ready in $DEST"
