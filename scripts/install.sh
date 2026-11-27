#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

arch="${ARCH:-$(uname -m)}"
case "$arch" in
  arm64|x86_64) ;;
  *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac

dest="${DEST:-/Applications/Trifold.app}"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

app="$stage/Trifold.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$stage/modules"
cp Resources/Info.plist "$contents/Info.plist"
iconutil -c icns Resources/Trifold.iconset -o "$contents/Resources/Trifold.icns"

flags=(-O -target "${arch}-apple-macos13" -module-cache-path "$stage/modules" -file-prefix-map "$PWD=." -file-compilation-dir .)
echo "Building Trifold ($arch)..."
xcrun swiftc "${flags[@]}" -parse-as-library Sources/GroupEntry/GroupEntryMain.swift -o "$contents/Resources/TrifoldGroupEntry"
xcrun swiftc "${flags[@]}" -module-name Trifold Sources/Trifold/*.swift -o "$contents/MacOS/Trifold"

codesign --force --sign - --identifier org.trifoldapp.Trifold.group-helper "$contents/Resources/TrifoldGroupEntry"
codesign --force --sign - --identifier org.trifoldapp.Trifold "$app"
codesign --verify --deep --strict "$app"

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
