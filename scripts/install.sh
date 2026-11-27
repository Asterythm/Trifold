#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

arch="${ARCH:-$(uname -m)}"
dest="${DEST:-/Applications/Trifold.app}"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

app="$stage/Trifold.app"
echo "Building Trifold ($arch)..."
ARCH="$arch" ./scripts/build.sh "$app"

if pgrep -x Trifold >/dev/null 2>&1; then
  echo "Stopping running Trifold..."
  osascript -e 'tell application "Trifold" to quit' >/dev/null 2>&1 || true
  sleep 0.5
  pkill -x Trifold >/dev/null 2>&1 || true
fi

echo "Installing to $dest..."
rm -rf "$dest"
cp -R "$app" "$dest"
xattr -dr com.apple.quarantine "$dest" >/dev/null 2>&1 || true

echo "Launching Trifold..."
open "$dest"
echo "Done: $dest"
