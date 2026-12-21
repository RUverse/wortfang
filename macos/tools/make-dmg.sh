#!/bin/bash
# Packs macos/app/Wortfang.app (from build-app.sh) into a disk image with a shortcut to Applications.
#   macos/tools/make-dmg.sh [output.dmg]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$(dirname "$here")/app/Wortfang.app"
out="${1:-$(dirname "$here")/app/Wortfang.dmg}"
[ -d "$app" ] || { echo "Build the app first: macos/tools/build-app.sh"; exit 1; }

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R "$app" "$stage/Wortfang.app"
ln -s /Applications "$stage/Applications"

rm -f "$out"
# hdiutil now and then reports "Resource busy" on a freshly written folder; a second try gets through.
for attempt in 1 2 3; do
    hdiutil create -volname Wortfang -srcfolder "$stage" -ov -format UDZO "$out" && break
    [ "$attempt" = 3 ] && exit 1
    sleep 3
done
echo "packed $out"
