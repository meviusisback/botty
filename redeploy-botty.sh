#!/usr/bin/env bash
# Redeploy botty from this workspace to the installed Omarchy plugin,
# then restart the shell. Run this after editing Panel.qml / botty_backend.py.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEST_DIR="$HOME/.config/omarchy/plugins/meviusisback.botty"

if [[ -L "$DEST_DIR" || ! -d "$DEST_DIR" ]]; then
  echo "ERROR: plugin dir missing or symlinked: $DEST_DIR" >&2
  exit 1
fi

for f in Panel.qml ThemedScrollBar.qml botty_backend.py Model.js ActiveMark.js manifest.json; do
  if [[ ! -f "$SRC_DIR/$f" ]]; then
    echo "ERROR: missing source file: $SRC_DIR/$f" >&2
    exit 1
  fi
  if [[ -L "$DEST_DIR/$f" ]]; then
    echo "ERROR: refusing symlinked destination: $DEST_DIR/$f" >&2
    exit 1
  fi
  cp -- "$SRC_DIR/$f" "$DEST_DIR/$f"
  echo "copied $f"
done

omarchy restart shell
echo "botty redeployed + shell restarted"
