#!/bin/bash
# Builds Wortfang.app into macos/app. Universal (Apple silicon and Intel) with --universal.
# The app is signed ad hoc, so macOS asks for screen access again after every rebuild.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$(dirname "$here")"
out="$pkg/app/Wortfang.app"

archs=()
[ "${1:-}" = "--universal" ] && archs=(--arch arm64 --arch x86_64)
cd "$pkg"
swift build -c release ${archs[@]+"${archs[@]}"}
bin="$(swift build -c release ${archs[@]+"${archs[@]}"} --show-bin-path)/Wortfang"

rm -rf "$out"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp "$bin" "$out/Contents/MacOS/Wortfang"
cp "$pkg/Resources/Info.plist" "$out/Contents/Info.plist"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swift "$here/make-assets.swift" "$work/AppIcon.iconset" "$work/sample.png" >/dev/null
iconutil -c icns "$work/AppIcon.iconset" -o "$out/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$out"
echo "built $out"
