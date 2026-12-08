#!/bin/bash
# Mirrorcord: one-time setup for touch control. Mirrorcord runs this when you click "Set Up".
#
# Puts everything in ~/Library/Application Support/Mirrorcord (nothing else on the Mac changes; delete that
# folder to undo):
#   helper/.venv   a private Python environment with pymobiledevice3 (open source, from PyPI)
#   python/        only if this Mac has no usable Python: a self-contained Python 3.13 from
#                  python-build-standalone (github.com/astral-sh/python-build-standalone), checked by SHA-256
#
# Lines starting with "STEP " are shown in the app; "FAIL " is the message shown if setup stops.
# For testing: MIRRORCORD_HELPER_DIR=<dir>/helper puts everything under <dir>; MIRRORCORD_PYTHON=download
# skips any Python already on the Mac.
set -uo pipefail
PMD_VERSION="11.70.0"
DEST="${MIRRORCORD_HELPER_DIR:-$HOME/Library/Application Support/Mirrorcord/helper}"
BASE="$(dirname "$DEST")"
OWN_PYTHON="$BASE/python"

PBS_RELEASE="20261201"
PBS_VERSION="3.13.18"
PBS_URL_ARM="https://github.com/astral-sh/python-build-standalone/releases/download/$PBS_RELEASE/cpython-$PBS_VERSION%2B$PBS_RELEASE-aarch64-apple-darwin-install_only.tar.gz"
PBS_SHA_ARM="2b0c3a141c5af9ea19383ecfc42fd52158e9ef74cfdaf5a18050534436bf27b1"
PBS_URL_INTEL="https://github.com/astral-sh/python-build-standalone/releases/download/$PBS_RELEASE/cpython-$PBS_VERSION%2B$PBS_RELEASE-x86_64-apple-darwin-install_only.tar.gz"
PBS_SHA_INTEL="2ed9f2af4634f6bf424ef4b0f931a8df5fca11c5f2bf102f1663b7c10dc5b423"

step() { echo "STEP $*"; }
fail() { echo "FAIL $*"; exit 1; }
python_ok() { "$1" -c 'import sys, venv, ensurepip; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1; }

find_python() {
  [ "${MIRRORCORD_PYTHON:-}" = "download" ] && return 1
  local c
  for c in "$OWN_PYTHON/bin/python3" \
           /Library/Frameworks/Python.framework/Versions/Current/bin/python3 \
           /opt/homebrew/bin/python3 /usr/local/bin/python3 \
           $(command -v python3.13 python3.12 python3.11 python3.10 2>/dev/null || true); do
    if [ -x "$c" ] && python_ok "$c"; then PY="$c"; return 0; fi
  done
  # Apple's /usr/bin/python3 is real only once the Command Line Tools are installed; otherwise it's an installer stub.
  if xcode-select -p >/dev/null 2>&1 && python_ok /usr/bin/python3; then PY=/usr/bin/python3; return 0; fi
  return 1
}

download_python() {
  local url sum tmp
  if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ]; then url="$PBS_URL_ARM"; sum="$PBS_SHA_ARM"
  else url="$PBS_URL_INTEL"; sum="$PBS_SHA_INTEL"; fi
  step "Downloading Python $PBS_VERSION (about 25 MB)…"
  mkdir -p "$BASE"
  tmp="$BASE/python-download.tar.gz"
  curl -fsSL --retry 3 --connect-timeout 20 -o "$tmp" "$url" \
    || { rm -f "$tmp"; fail "Couldn't download Python. Check the internet connection and try again."; }
  echo "$sum  $tmp" | shasum -a 256 -c - >/dev/null 2>&1 \
    || { rm -f "$tmp"; fail "The Python download was damaged (checksum didn't match). Try again."; }
  rm -rf "$OWN_PYTHON"; mkdir -p "$OWN_PYTHON"
  tar -xzf "$tmp" -C "$OWN_PYTHON" --strip-components 1 || { rm -f "$tmp"; fail "Couldn't unpack Python."; }
  rm -f "$tmp"
  python_ok "$OWN_PYTHON/bin/python3" || fail "The downloaded Python doesn't run on this Mac."
  PY="$OWN_PYTHON/bin/python3"
  echo "Python $PBS_VERSION is in $OWN_PYTHON"
}

# Builds the environment with $PY. Only ready-made packages (wheels), so no compilers or developer tools are needed.
install_with() {
  echo "Using $("$PY" --version 2>&1) from $PY"
  mkdir -p "$DEST"
  rm -rf "$DEST/.venv"
  "$PY" -m venv "$DEST/.venv" || return 1
  "$DEST/.venv/bin/python" -m pip install --disable-pip-version-check --quiet --upgrade pip || return 1
  step "Downloading pymobiledevice3 (about 200 MB, a minute or two)…"
  "$DEST/.venv/bin/python" -m pip install --disable-pip-version-check --progress-bar off --only-binary=:all: \
    "pymobiledevice3==$PMD_VERSION" || return 1
  step "Checking the touch helper…"
  "$DEST/.venv/bin/python" -c "import pymobiledevice3.remote.core_device.hid_service, pymobiledevice3.services.amfi" || return 1
}

step "Getting ready…"
if find_python; then
  if ! install_with; then
    [ "$PY" = "$OWN_PYTHON/bin/python3" ] && fail "Setup couldn't download everything it needs. Check the internet connection and try again."
    echo "That Python didn't work for this; using Mirrorcord's own copy instead."
    download_python
    install_with || fail "Setup couldn't download everything it needs. Check the internet connection and try again."
  fi
else
  echo "No Python 3.9 or later on this Mac."
  download_python
  install_with || fail "Setup couldn't download everything it needs. Check the internet connection and try again."
fi
echo "Touch control is set up in: $DEST"
step "Done"
