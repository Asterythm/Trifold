#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <output-app-path>" >&2
  exit 1
fi

cd "$(dirname "$0")/.."

app="$1"
arch="${ARCH:-arm64}"
identity="${SIGN_IDENTITY:--}"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

compile_arch() {
  local target_arch="$1"
  local out_dir="$2"
  mkdir -p "$out_dir" "$stage/modules-$target_arch"
  local flags=(
    -O
    -target "${target_arch}-apple-macos13"
    -module-cache-path "$stage/modules-$target_arch"
    -file-prefix-map "$PWD=."
    -file-compilation-dir .
  )
  xcrun swiftc "${flags[@]}" -parse-as-library Sources/GroupEntry/GroupEntryMain.swift -o "$out_dir/TrifoldGroupEntry"
  xcrun swiftc "${flags[@]}" -module-name Trifold Sources/Trifold/*.swift -o "$out_dir/Trifold"
}

contents="$app/Contents"
rm -rf "$app"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp Resources/Info.plist "$contents/Info.plist"
iconutil -c icns Resources/Trifold.iconset -o "$contents/Resources/Trifold.icns"

case "$arch" in
  arm64|x86_64)
    compile_arch "$arch" "$stage/$arch"
    cp "$stage/$arch/TrifoldGroupEntry" "$contents/Resources/TrifoldGroupEntry"
    cp "$stage/$arch/Trifold" "$contents/MacOS/Trifold"
    ;;
  universal)
    compile_arch arm64 "$stage/arm64"
    compile_arch x86_64 "$stage/x86_64"
    lipo -create "$stage/arm64/TrifoldGroupEntry" "$stage/x86_64/TrifoldGroupEntry" -output "$contents/Resources/TrifoldGroupEntry"
    lipo -create "$stage/arm64/Trifold" "$stage/x86_64/Trifold" -output "$contents/MacOS/Trifold"
    ;;
  *)
    echo "Unsupported architecture: $arch (use arm64, x86_64, or universal)" >&2
    exit 1
    ;;
esac

codesign --force --sign "$identity" --identifier org.trifoldapp.Trifold.group-helper "$contents/Resources/TrifoldGroupEntry"
codesign --force --sign "$identity" --identifier org.trifoldapp.Trifold "$app"
codesign --verify --deep --strict "$app"
