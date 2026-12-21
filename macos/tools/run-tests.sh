#!/bin/bash
# Runs the headless self-tests against a generated mock game screen, like tools/run-tests.ps1 on Windows.
# The overlay tests need an internet connection (for the translator); --ocr-only runs just the offline checks.
# Output (screenshots, reports, test data) goes to macos/tools/test and never touches your real word list.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
pkg="$(dirname "$here")"
t="$here/test"
mkdir -p "$t"
[ -f "$t/sample-game.png" ] || swift "$here/make-assets.swift" "$t/Wortfang.iconset" "$t/sample-game.png" >/dev/null

(cd "$pkg" && swift build -c release 2>&1 | grep -E "error|warning: " | sort -u)
bin="$(cd "$pkg" && swift build -c release --show-bin-path)/Wortfang"
data="$t/data"
rm -rf "$data" "$t"/*.txt "$t"/overlay-*.png "$t"/main-*.png
failed=0

run() {
    "$bin" --data "$data" "$@"
    local code=$?
    echo "exit $code: ${*//$t/.}"
    [ $code -eq 0 ] || failed=1
    for f in selftest-error.txt error.log; do
        [ -f "$data/$f" ] && { head -25 "$data/$f"; rm "$data/$f"; }
    done
}

img="$t/sample-game.png"
# Offline: text recognition has to find these words on the mock screen.
run --test-ocr "$img" "$t/ocr.txt" --find Räuber,verschollenen,Goldmünzen,Rüstung,Gefallen

if [ "${1:-}" != "--ocr-only" ]; then
    run --test-overlay "$img" "$t/overlay-1.png" --click Räuber --save --save-sentence --report "$t/report-1.txt"
    run --test-overlay "$img" "$t/overlay-2.png" --click ordentliche --save --report "$t/report-2.txt"
    run --test-overlay "$img" "$t/overlay-3.png" --click schuldet --to Gefallen --save --report "$t/report-3.txt"
    run --test-overlay "$img" "$t/overlay-4.png" --click verschollenen --save --report "$t/report-4.txt"
    run --test-overlay "$img" "$t/overlay-5.png" --click Straßen --save --report "$t/report-5.txt"
    run --test-overlay "$img" "$t/overlay-6.png" --click Schwert --save --report "$t/report-6.txt"
    run --test-overlay "$img" "$t/overlay-7.png" --type kragen --save --report "$t/report-7.txt"
    run --test-main "$t/main-0.png" --tab 0
    run --test-main "$t/main-1.png" --tab 1
    run --test-main "$t/main-2.png" --tab 2
fi

echo "--- ocr"; cat "$t/ocr.txt"
if [ "${1:-}" != "--ocr-only" ]; then
    echo "--- reports"
    for f in "$t"/report-*.txt; do echo "[$(basename "$f")]"; grep -E "read in|select|typed" "$f"; done
    echo "--- saved words"
    [ -f "$data/wordlist.json" ] && python3 -c '
import json, sys
for e in json.load(open(sys.argv[1], encoding="utf-8-sig")):
    print("{Article} {Word} [{BaseForm}] = {Translation} | {Details} | {Context} => {ContextTranslation}".format(**e))
' "$data/wordlist.json"
fi
exit $failed
