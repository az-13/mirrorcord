#!/bin/bash
# One measured run: trial.sh <label> <usb|wifi> <seconds>
# Needs: PMD_PYTHON (a Python with pymobiledevice3 11.45), WIFI_TEST_DIR (state folder outside the repo, holding
# udid + phone_ip and receiving the logs), and the compiled viewer at $WIFI_TEST_DIR/wviewer
# (swiftc -O wviewer.swift -o "$WIFI_TEST_DIR/wviewer").
# Prints the viewer's summary, the packet-trace report and the average CPU of both processes.
here=$(cd "$(dirname "$0")" && pwd)
W=${WIFI_TEST_DIR:?set WIFI_TEST_DIR}
label=$1 via=$2 secs=$3
cd "$W" || exit 1
WT_TRACE="$W/trace-$label.csv" "${PMD_PYTHON:?set PMD_PYTHON}" -I "$here/wifi_stream.py" "$via" 8080 > "$W/server-$label.log" 2>&1 &
SP=$!
for _ in $(seq 1 120); do grep -qE "serving on|Traceback" "$W/server-$label.log" && break; perl -e "select(undef,undef,undef,0.5)"; done
if ! grep -q "serving on" "$W/server-$label.log"; then
    echo "[$label] server failed:"; tail -6 "$W/server-$label.log" | cut -c1-200
    kill $SP 2>/dev/null; exit 1
fi
for _ in $(seq 1 60); do nc -z 127.0.0.1 8080 2>/dev/null && break; perl -e "select(undef,undef,undef,0.5)"; done
"$W/wviewer" http://127.0.0.1:8080 "$secs" headless > "$W/view-$label.log" 2>&1 &
VP=$!
perl -e "select(undef,undef,undef,3)"
cpu=$(top -l $(((secs - 4) / 2)) -s 2 -pid $SP -pid $VP -stats pid,cpu 2>/dev/null |
      awk -v s=$SP -v v=$VP '$1==s&&n1++>0{a+=$2;c++} $1==v&&n2++>0{b+=$2;d++} END{printf "tunnel+server %.0f%%, viewer %.0f%%", (c?a/c:0), (d?b/d:0)}')
wait $VP
kill -INT $SP 2>/dev/null; wait $SP 2>/dev/null
echo "== [$label] over $via"
grep -E "lockdown over|tunnel up|reachable|control service|CONTROL|answer" "$W/server-$label.log"
grep -E "hardware decode|decoded frame size|SUMMARY" "$W/view-$label.log"
python3 "$here/trace_report.py" "$W/trace-$label.csv"
echo "CPU (top, averaged; 100% = one core): $cpu"
