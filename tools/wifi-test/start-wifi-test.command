#!/bin/zsh
# Mirrorcord Wi-Fi test: mirror and control the iPhone over Wi-Fi, without the cable.
# Double-click to start. To stop, close the phone window (or this Terminal window).
#
# Needs the Python environment with pymobiledevice3 at ~/iPhoneMirroring/.venv, an iPhone that has been plugged into
# this Mac and trusted before, with "Show this iPhone when on Wi-Fi" on in Finder, and both on the same network.
# Logs (no names, nothing typed) go to ~/Library/Application Support/Mirrorcord Wi-Fi Test/logs, including a timing
# log of every video packet (about 45 MB an hour; the newest 10 are kept) that tools/wifi-test/trace_report.py reads
# to tell Wi-Fi hiccups from moments when the phone's screen simply wasn't changing.
#
# The Mac's AirDrop radio (awdl0) makes Wi-Fi video stutter about twice a second. If the one-time setup has been run
# ("Set Up AirDrop Radio Switch"), this switches the radio off while the test runs, switches it off again if macOS
# turns it on, and switches it back on when the test ends (also if this Terminal window is closed). A restart of
# the Mac also brings it back. Without the setup it leaves the radio alone.
#
# For testing: WT_VIEW_ONLY=1 shows the phone without control.
emulate -L zsh
HERE=${0:A:h}
STATE="$HOME/Library/Application Support/Mirrorcord Wi-Fi Test"
PY="$HOME/iPhoneMirroring/.venv/bin/python"
mkdir -p "$STATE/logs"
LOG="$STATE/logs/$(date +%Y-%m-%d_%H%M%S)"
old=("$STATE"/logs/*-timing-*.csv(Nom[10,-1])); (( $#old )) && rm -f -- $old   # keep the newest timing logs only

print "Mirrorcord Wi-Fi test"
print "To stop: close the phone window.\n"
if [[ ! -x $PY ]]; then print "Can't find the Python this test needs ($PY)."; exit 1; fi
if nc -z 127.0.0.1 8081 2>/dev/null; then print "The test is already running (or something else uses port 8081)."; exit 1; fi

RADIO_GUARD=
if sudo -n -l /sbin/ifconfig awdl0 down >/dev/null 2>&1; then
  sudo -n /sbin/ifconfig awdl0 down && print "AirDrop radio: off until you close the phone window."
  ( while kill -0 $$ 2>/dev/null; do
      sleep 2
      if /sbin/ifconfig awdl0 | /usr/bin/grep -q '<UP' && kill -0 $$ 2>/dev/null; then
        sudo -n /sbin/ifconfig awdl0 down && print -r "$(date +%T) macOS switched the AirDrop radio on; switched it off again" >> "$LOG-airdrop-radio.txt"
      fi
    done ) &
  RADIO_GUARD=$!
else
  print "AirDrop radio: left as it is (run \"Set Up AirDrop Radio Switch\" once to switch it automatically)."
fi

VIEWER=; SERVER=
stop_server() {
  [[ -n $SERVER ]] || return
  kill -INT $SERVER 2>/dev/null
  for i in {1..10}; do kill -0 $SERVER 2>/dev/null || break; sleep 0.5; done
  kill -TERM $SERVER 2>/dev/null
  SERVER=
}
finish() {
  stop_server
  [[ -n $VIEWER ]] && kill $VIEWER 2>/dev/null
  if [[ -n $RADIO_GUARD ]]; then
    kill $RADIO_GUARD 2>/dev/null
    sudo -n /sbin/ifconfig awdl0 up && print "AirDrop radio: back on."
    RADIO_GUARD=
  fi
}
trap finish EXIT
trap 'exit 0' INT TERM HUP

if [[ -n $WT_VIEW_ONLY ]]; then
  WV_CODEC=h264 WV_RECONNECT=1 "$HERE/Wi-Fi Mirror" http://127.0.0.1:8081 > "$LOG-viewer.txt" 2>&1 &
else
  WV_CODEC=h264 WV_CONTROL=http://127.0.0.1:8080 "$HERE/Wi-Fi Mirror" http://127.0.0.1:8081 > "$LOG-viewer.txt" 2>&1 &
fi
VIEWER=$!

attempt=0
while kill -0 $VIEWER 2>/dev/null; do
  print "Looking for the iPhone on this network…"
  attempt=$((attempt + 1))
  WIFI_TEST_DIR=$STATE WT_APP=1 WT_CODEC=h264 WT_LOG="$LOG-connection.txt" WT_TRACE="$LOG-timing-$attempt.csv" \
    "$PY" -I "$HERE/wifi_stream.py" wifi 8080 &
  SERVER=$!
  while kill -0 $SERVER 2>/dev/null && kill -0 $VIEWER 2>/dev/null; do sleep 1; done
  stop_server
  kill -0 $VIEWER 2>/dev/null || break
  print "Trying again in 2 seconds…"
  sleep 2
done
print "\nStopped. You can close this window."
