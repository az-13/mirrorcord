#!/bin/zsh
# Mirrorcord Wi-Fi test: mirror and control the iPhone over Wi-Fi, without the cable.
# Double-click to start. To stop, close the phone window (or this Terminal window).
#
# Needs the Python environment with pymobiledevice3 at ~/iPhoneMirroring/.venv, an iPhone that has been plugged into
# this Mac and trusted before, with "Show this iPhone when on Wi-Fi" on in Finder, and both on the same network.
# Logs (no names, nothing typed) go to ~/Library/Application Support/Mirrorcord Wi-Fi Test/logs.
#
# For testing: WT_VIEW_ONLY=1 shows the phone without control.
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
