#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${ROOT}/artifacts/demos"
DURATION="${DEMO_DURATION:-16}"
FIXTURE="${ROOT}/build/Debug/GrammarCheckerFixture.app"
PAGE="file://${ROOT}/Tests/Fixtures/browser-fields.html"

mkdir -p "${OUT}"

record_case() {
  local name="$1"
  shift
  local file="${OUT}/${name}.mp4"
  rm -f "${file}"
  screencapture -v -V "${DURATION}" -D 1 -C -k "${file}" &
  local recorder=$!
  sleep 1
  "$@"
  wait "${recorder}"
  test -s "${file}"
  echo "Recorded ${file}"
}

fixture_case() {
  open "${FIXTURE}"
  sleep 2
  osascript <<'APPLESCRIPT'
tell application "GrammarCheckerFixture" to activate
tell application "System Events"
  tell process "GrammarCheckerFixture"
    set value of text field 1 of window 1 to "She go to the store yesterday."
    set focused of text field 1 of window 1 to true
    delay 5
    set focused of text area 1 of scroll area 1 of window 1 to true
  end tell
end tell
delay 9
APPLESCRIPT
}

textedit_case() {
  osascript <<'APPLESCRIPT'
tell application "TextEdit"
  activate
  make new document with properties {text:"Teh report is ready but it contain several mistake."}
end tell
tell application "System Events" to tell process "TextEdit" to set focused of text area 1 of scroll area 1 of window 1 to true
delay 10
APPLESCRIPT
}

notes_case() {
  osascript <<'APPLESCRIPT'
tell application "Notes"
  activate
end tell
tell application "System Events"
  tell process "Notes"
    keystroke "n" using command down
    delay 1
    keystroke "GrammarChecker Demo"
    key code 36
    keystroke "Due to the fact that the report is long, it is hard to read."
  end tell
end tell
delay 9
APPLESCRIPT
}

browser_case() {
  local app="$1"
  open -a "${app}" "${PAGE}"
  sleep 4
  osascript - "${app}" <<'APPLESCRIPT'
on run argv
  set appName to item 1 of argv
  tell application appName to activate
  tell application "System Events"
    tell process appName
      key code 48
      delay 5
      key code 48
    end tell
  end tell
  delay 8
end run
APPLESCRIPT
}

if [[ ! -d "${FIXTURE}" ]]; then
  xcodebuild -project "${ROOT}/GrammarCheckerMac.xcodeproj" \
    -target GrammarCheckerFixture -configuration Debug \
    CONFIGURATION_BUILD_DIR="${ROOT}/build/Debug" build
fi

record_case native-fixture fixture_case
record_case textedit textedit_case
record_case notes notes_case
record_case chrome browser_case "Google Chrome"
record_case brave browser_case "Brave Browser"
record_case firefox browser_case "Firefox"
