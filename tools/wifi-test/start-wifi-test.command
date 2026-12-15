#!/bin/zsh
# Mirrorcord Wi-Fi test: mirror and control the iPhone over Wi-Fi, without the cable.
# Double-click to start. To stop, close the phone window (or this Terminal window).
#
# Needs the Python environment with pymobiledevice3 at ~/iPhoneMirroring/.venv, an iPhone that has been plugged into
# this Mac and trusted before, with "Show this iPhone when on Wi-Fi" on in Finder, and both on the same network.
# Logs (no names, nothing typed) go to ~/Library/Application Support/Mirrorcord Wi-Fi Test/logs.
#
# For testing: WT_RADIO=keep skips the AirDrop radio question; WT_VIEW_ONLY=1 shows the phone without control.
emulate -L zsh
HERE=${0:A:h}
STATE="$HOME/Library/Application Support/Mirrorcord Wi-Fi Test"
PY="$HOME/iPhoneMirroring/.venv/bin/python"
mkdir -p "$STATE/logs"
LOG="$STATE/logs/$(date +%Y-%m-%d_%H%M%S)"

print "Mirrorcord Wi-Fi test"
print "To stop: close the phone window.\n"
if [[ ! -x $PY ]]; then print "Can't find the Python this test needs ($PY)."; exit 1; fi
if nc -z 127.0.0.1 8081 2>/dev/null; then print "The test is already running (or something else uses port 8081)."; exit 1; fi

# The Mac's AirDrop radio (awdl0) makes Wi-Fi video stutter about twice a second. Offer to switch it off until the
# test ends: a small loop runs as root, switches the radio off whenever it finds it on (each time is logged), and
# switches it back on within 2 seconds of this script ending. Restarting the Mac also brings it back.
if [[ $WT_RADIO != keep ]]; then
  choice=$(osascript -e 'button returned of (display dialog "For smooth video, switch off this Mac’s AirDrop radio while the test runs?

AirDrop, Handoff and Sidecar pause until you close the test. macOS will ask for your password." buttons {"Keep it on", "Switch it off"} default button "Switch it off" with title "iPhone over Wi-Fi")' 2>/dev/null)
  if [[ $choice == "Switch it off" ]]; then
    RADIO="$LOG-airdrop-radio.txt"
    : > "$RADIO"
    guard="(while kill -0 $$ 2>/dev/null; do if /sbin/ifconfig awdl0 | /usr/bin/grep -q '<UP'; then /sbin/ifconfig awdl0 down; /bin/date '+%H:%M:%S radio was on: switched it off' >> '$RADIO'; fi; /bin/sleep 2; done; /sbin/ifconfig awdl0 up; /bin/date '+%H:%M:%S test ended: radio back on' >> '$RADIO') >/dev/null 2>&1 &"
    if osascript -e "do shell script \"$guard\" with administrator privileges" >/dev/null 2>&1; then
      print "AirDrop radio: off until you close the test."
    else
      print "AirDrop radio: left on (no password given), so expect some stutter."
    fi
  else
    print "AirDrop radio: left on, so expect some stutter."
  fi
fi

VIEWER=; SERVER=
stop_server() {
  [[ -n $SERVER ]] || return
  kill -INT $SERVER 2>/dev/null
  for i in {1..10}; do kill -0 $SERVER 2>/dev/null || break; sleep 0.5; done
  kill -TERM $SERVER 2>/dev/null
  SERVER=
}
trap 'stop_server; [[ -n $VIEWER ]] && kill $VIEWER 2>/dev/null; exit 0' INT TERM HUP

if [[ -n $WT_VIEW_ONLY ]]; then
  WV_CODEC=h264 WV_RECONNECT=1 "$HERE/Wi-Fi Mirror" http://127.0.0.1:8081 > "$LOG-viewer.txt" 2>&1 &
else
  WV_CODEC=h264 WV_CONTROL=http://127.0.0.1:8080 "$HERE/Wi-Fi Mirror" http://127.0.0.1:8081 > "$LOG-viewer.txt" 2>&1 &
fi
VIEWER=$!

while kill -0 $VIEWER 2>/dev/null; do
  print "Looking for the iPhone on this network…"
  WIFI_TEST_DIR=$STATE WT_APP=1 WT_CODEC=h264 WT_LOG="$LOG-connection.txt" "$PY" -I "$HERE/wifi_stream.py" wifi 8080 &
  SERVER=$!
  while kill -0 $SERVER 2>/dev/null && kill -0 $VIEWER 2>/dev/null; do sleep 1; done
  stop_server
  kill -0 $VIEWER 2>/dev/null || break
  print "Trying again in 5 seconds…"
  sleep 5
done
print "\nStopped. You can close this window."
