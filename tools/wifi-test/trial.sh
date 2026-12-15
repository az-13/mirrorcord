#!/bin/bash
# One measured run: trial.sh <label> <usb|wifi> <seconds>
# Needs: PMD_PYTHON (a Python with pymobiledevice3 11.45), WIFI_TEST_DIR (state folder outside the repo, holding
# udid + phone_ip and receiving the logs), and the compiled viewer at $WIFI_TEST_DIR/wviewer
# (swiftc -O wviewer.swift -o "$WIFI_TEST_DIR/wviewer"). WT_CODEC=h264 views the H.264 relay instead.
# Prints the viewer's summary, the packet-trace report and the average CPU of the processes involved, including
# any VideoToolbox decoder service the viewer starts (hardware decoding runs there, not in the viewer).
here=$(cd "$(dirname "$0")" && pwd)
W=${WIFI_TEST_DIR:?set WIFI_TEST_DIR}
label=$1 via=$2 secs=$3
cd "$W" || exit 1
vport=8080
if [ "$WT_CODEC" = h264 ]; then vport=8081; export WV_CODEC=h264; fi
WT_TRACE="$W/trace-$label.csv" "${PMD_PYTHON:?set PMD_PYTHON}" -I "$here/wifi_stream.py" "$via" 8080 > "$W/server-$label.log" 2>&1 &
SP=$!
for _ in $(seq 1 120); do grep -qE "serving on|Traceback" "$W/server-$label.log" && break; perl -e "select(undef,undef,undef,0.5)"; done
if ! grep -q "serving on" "$W/server-$label.log"; then
    echo "[$label] server failed:"; tail -6 "$W/server-$label.log" | cut -c1-200
    kill $SP 2>/dev/null; exit 1
fi
for _ in $(seq 1 60); do nc -z 127.0.0.1 $vport 2>/dev/null && break; perl -e "select(undef,undef,undef,0.5)"; done
before=$(pgrep VTDecoderXPCService | sort)
"$W/wviewer" http://127.0.0.1:$vport "$secs" headless > "$W/view-$label.log" 2>&1 &
VP=$!
perl -e "select(undef,undef,undef,3)"
vt=$(comm -13 <(echo "$before") <(pgrep VTDecoderXPCService | sort) | tr '\n' ' ')
vtargs=""; for p in $vt; do vtargs="$vtargs -pid $p"; done
cpu=$(top -l $(((secs - 4) / 2)) -s 2 -pid $SP -pid $VP $vtargs -stats pid,cpu 2>/dev/null |
      awk -v s=$SP -v v=$VP -v t="$vt" 'BEGIN{split(t, a, " "); for (i in a) vt[a[i]]=1}
           $1==s{if(n1++>0){x+=$2;c++}} $1==v{if(n2++>0){y+=$2;d++}} ($1 in vt){if(seen[$1]++>0){z+=$2;e++}}
           END{printf "tunnel+server %.0f%%, viewer %.0f%%, its decoder service %.0f%%", (c?x/c:0), (d?y/d:0), (e?z/(e/(length(vt)?length(vt):1)):0)}')
wait $VP
kill -INT $SP 2>/dev/null; wait $SP 2>/dev/null
echo "== [$label] over $via"
grep -E "offering|lockdown over|tunnel up|reachable|control service|CONTROL|slices ending" "$W/server-$label.log"
grep -E "answer" "$W/server-$label.log" | head -1 | grep -oE "'TxPayloadType': [0-9]+"
grep -E "hardware|decoded frame size|SUMMARY" "$W/view-$label.log"
python3 "$here/trace_report.py" "$W/trace-$label.csv"
echo "CPU (top, averaged; 100% = one core): $cpu"
