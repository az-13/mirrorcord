#!/bin/bash
# Pocketpane: one-time setup for touch control.
#
# Creates a private Python environment with pymobiledevice3 (open source, from PyPI) in
#   ~/Library/Application Support/Pocketpane/helper
# Nothing else on the Mac changes. To undo, delete that folder.
# Pocketpane runs this when you click "Set Up". You can also run it yourself: bash install-helper.sh
set -euo pipefail
PMD_VERSION="11.70.0"
DEST="${POCKETPANE_HELPER_DIR:-$HOME/Library/Application Support/Pocketpane/helper}"

python_ok() { "$1" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; }

PY=""
for candidate in /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
                 /opt/homebrew/bin/python3 /usr/local/bin/python3 \
                 $(command -v python3.13 python3.12 python3.11 python3.10 2>/dev/null || true); do
  if [ -x "$candidate" ] && python_ok "$candidate"; then PY="$candidate"; break; fi
done
# Apple's /usr/bin/python3 is real only once the Command Line Tools are installed; otherwise it's an installer stub.
if [ -z "$PY" ] && xcode-select -p >/dev/null 2>&1 && python_ok /usr/bin/python3; then PY=/usr/bin/python3; fi
if [ -z "$PY" ]; then
  echo "Python 3.9 or later is needed. Install it from https://www.python.org/downloads/macos/" >&2
  echo "(or run: xcode-select --install), then try again." >&2
  exit 2
fi

echo "Using $("$PY" --version 2>&1) from $PY"
mkdir -p "$DEST"
rm -rf "$DEST/.venv"
"$PY" -m venv "$DEST/.venv"
"$DEST/.venv/bin/python" -m pip install --disable-pip-version-check --quiet --upgrade pip
echo "Downloading pymobiledevice3 $PMD_VERSION and what it needs (about 200 MB)..."
"$DEST/.venv/bin/python" -m pip install --disable-pip-version-check --progress-bar off "pymobiledevice3==$PMD_VERSION"
"$DEST/.venv/bin/python" -c "import pymobiledevice3.remote.core_device.hid_service" \
  || { echo "pymobiledevice3 installed, but its input service module is missing." >&2; exit 3; }
echo "Touch control is set up in: $DEST"
