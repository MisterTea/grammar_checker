#!/usr/bin/env bash
# Runs the live-model iOS tests against the real Gemma 4 E2B model in a
# simulator. run_tests.sh runs the unit and scripted UI tests.
# Usage: ios/scripts/run_e2e.sh [simulator-udid] [xcodebuild test args...]
set -euo pipefail

cd "$(dirname "$0")/.."
DEVICE="${1:-F4469AD6-6F74-46D3-85F2-E93EA71402B5}"
shift || true
# The macOS app's download, so all platforms test the same GGUF.
MODEL="${GEMMA_GGUF:-$HOME/Library/Application Support/GrammarChecker/gemma-4-E2B-it-Q4_K_M.gguf}"
MODEL_URL="https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/0314792d7f1f7e229411f620751375812bb9faf2/gemma-4-E2B-it-Q4_K_M.gguf"
DD=build/e2e-dd
RESULTS=build/e2e-results.xcresult

xcrun simctl boot "$DEVICE" 2>/dev/null || true
xcrun simctl bootstatus "$DEVICE" -b >/dev/null

xcodebuild build-for-testing -project GrammarCheckerIOS.xcodeproj \
  -scheme GrammarCheckerApp -destination "id=$DEVICE" -derivedDataPath "$DD" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= -quiet
xcrun simctl install "$DEVICE" "$DD/Build/Products/Debug-iphonesimulator/GrammarChecker.app"

if [ ! -f "$MODEL" ]; then
  mkdir -p "$(dirname "$MODEL")"
  curl -L --fail -C - -o "$MODEL" "$MODEL_URL"
fi
GROUP=$(xcrun simctl get_app_container "$DEVICE" com.mistertea.grammarchecker.ios \
  group.com.mistertea.grammarchecker)
mkdir -p "$GROUP/Models"
rm -f "$GROUP/Models/gemma-4-E4B-it.litertlm"
# APFS clone: no second 5 GB copy.
cp -c "$MODEL" "$GROUP/Models/" 2>/dev/null || cp "$MODEL" "$GROUP/Models/"

# Show the software keyboard and start on the system keyboard, as a user
# typing before switching to Grammar Keyboard would.
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences HardwareKeyboardLastSeen -bool NO
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool NO
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences KeyboardLastUsed "en_US@sw=QWERTY;hw=Automatic"
xcrun simctl spawn "$DEVICE" defaults delete com.apple.keyboard.preferences KeyboardLastUsedForLanguage 2>/dev/null || true
xcrun simctl spawn "$DEVICE" defaults delete com.apple.keyboard.preferences KeyboardsCurrentAndNext 2>/dev/null || true

rm -rf "$RESULTS"
if [ $# -eq 0 ]; then
  set -- -only-testing:GrammarCheckerUITests/GrammarCheckerUITests -only-testing:GrammarCheckerTests/LiveRuntimeTests
fi
# Test diagnostics collection keeps xcodebuild waiting ~10 minutes after the run.
TEST_RUNNER_GRAMMAR_LIVE=1 xcodebuild test-without-building -project GrammarCheckerIOS.xcodeproj \
  -scheme GrammarCheckerApp -destination "id=$DEVICE" -derivedDataPath "$DD" \
  -resultBundlePath "$RESULTS" -collect-test-diagnostics never "$@"
