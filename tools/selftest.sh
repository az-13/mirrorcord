#!/bin/zsh
# Runs tools/selftest.swift against tools/mock_wda.py (no iPhone needed).
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
PORT=$(( 20000 + RANDOM % 20000 ))
python3 tools/mock_wda.py "$PORT" "$TMP/requests.jsonl" &
MOCK=$!
trap 'kill $MOCK 2>/dev/null; rm -rf "$TMP"' EXIT
swiftc -O -parse-as-library -target x86_64-apple-macos13.0 -o "$TMP/selftest" \
  tools/selftest.swift Mirrorcord/Log.swift Mirrorcord/Control/*.swift Mirrorcord/Native/*.swift \
  Mirrorcord/Wireless/{Heartbeat,WiFiFinder}.swift
sleep 0.5
"$TMP/selftest" "$PORT"
echo "--- requests the mock iPhone received ---"
python3 -c 'import json,sys
for l in open(sys.argv[1]):
    r=json.loads(l); b=json.dumps(r["body"])[:110] if r["body"] is not None else ""
    print(r["method"], r["path"], b)' "$TMP/requests.jsonl" | sort | uniq -c | sort -rn | head -20
