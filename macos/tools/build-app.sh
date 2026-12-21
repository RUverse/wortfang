#!/bin/bash
# Builds Wortfang.app into macos/app. Universal (Apple silicon and Intel) with --universal.
# The app is signed ad hoc, so macOS asks for screen access again after every rebuild.
# The version comes from WORTFANG_VERSION, else from the tag being built (v1.2.3, on GitHub or checked out here),
# else it stays as Resources/Info.plist has it.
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

version="${WORTFANG_VERSION:-}"
[ -z "$version" ] && [ "${GITHUB_REF_TYPE:-}" = tag ] && version="${GITHUB_REF_NAME:-}"
[ -z "$version" ] && version="$(git -C "$pkg" describe --tags --exact-match 2>/dev/null || true)"
version="${version#v}"
version="${version%%-*}" # macOS wants plain numbers: 1.2.3-beta is shown as 1.2.3
if [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$out/Contents/Info.plist"
fi
if [[ "${GITHUB_RUN_NUMBER:-}" =~ ^[0-9]+$ ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $GITHUB_RUN_NUMBER" "$out/Contents/Info.plist"
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
swift "$here/make-assets.swift" "$work/AppIcon.iconset" "$work/sample.png" >/dev/null
iconutil -c icns "$work/AppIcon.iconset" -o "$out/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$out"
echo "built $out"
