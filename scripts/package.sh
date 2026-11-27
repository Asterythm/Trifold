#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/image/Trifold.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$stage/modules" dist
cp Resources/Info.plist "$contents/Info.plist"
iconutil -c icns Resources/Trifold.iconset -o "$contents/Resources/Trifold.icns"

arch="${ARCH:-arm64}"
flags=(-O -target "${arch}-apple-macos13" -module-cache-path "$stage/modules" -file-prefix-map "$PWD=." -file-compilation-dir .)
xcrun swiftc "${flags[@]}" -parse-as-library Sources/GroupEntry/GroupEntryMain.swift -o "$contents/Resources/TrifoldGroupEntry"
xcrun swiftc "${flags[@]}" -module-name Trifold Sources/Trifold/*.swift -o "$contents/MacOS/Trifold"
codesign --force --sign - --identifier org.trifoldapp.Trifold.group-helper "$contents/Resources/TrifoldGroupEntry"
codesign --force --sign - --identifier org.trifoldapp.Trifold "$app"
codesign --verify --deep --strict "$app"
ln -s /Applications "$stage/image/Applications"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$contents/Info.plist")
name="Trifold-$version-$arch.dmg"
hdiutil create -quiet -fs HFS+ -volname Trifold -srcfolder "$stage/image" -nospotlight -format UDZO "$stage/$name"
hdiutil verify -quiet "$stage/$name"
mv "$stage/$name" "dist/$name"
echo "dist/$name"
