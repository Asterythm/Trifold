#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

arch="${ARCH:-arm64}"
app="$stage/image/Trifold.app"
mkdir -p "$stage/image" dist

ARCH="$arch" ./scripts/build.sh "$app"

ln -s /Applications "$stage/image/Applications"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist")
name="Trifold-$version-$arch.dmg"
hdiutil create -quiet -fs HFS+ -volname Trifold -srcfolder "$stage/image" -nospotlight -format UDZO "$stage/$name"
hdiutil verify -quiet "$stage/$name"
mv "$stage/$name" "dist/$name"
echo "dist/$name"
