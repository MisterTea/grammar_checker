#!/bin/zsh
# Records GrammarChecker underlining a TextEdit sentence and accepting each fix.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-${ROOT}/artifacts/demos/macos-accept.mp4}"
DURATION="${DEMO_DURATION:-45}"
HELPER="${TMPDIR:-/tmp}/grammar-demo-accept"

swiftc -O -o "${HELPER}" "${ROOT}/scripts/demo_accept.swift"
mkdir -p "$(dirname "${OUT}")"
rm -f "${OUT}"

osascript <<'APPLESCRIPT'
tell application "TextEdit"
  activate
  make new document with properties {text:"Their going to the libary tomorow."}
  set size of text of document 1 to 28
  set bounds of window 1 to {80, 80, 980, 480}
end tell
APPLESCRIPT
sleep 1

screencapture -v -V "${DURATION}" -R60,60,940,460 -C -k "${OUT}" &
recorder=$!
sleep 1
osascript -e 'tell application "System Events" to tell process "TextEdit" to set focused of text area 1 of scroll area 1 of window 1 to true'
sleep 6
"${HELPER}" Their libary tomorow
wait "${recorder}"
test -s "${OUT}"
echo "Recorded ${OUT}"
