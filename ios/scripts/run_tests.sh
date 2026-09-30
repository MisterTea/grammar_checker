#!/usr/bin/env bash
# Runs the iOS unit tests and the scripted UI tests with coverage. The
# scripted checker replaces the model, so no download is needed; the live
# model tests skip themselves (run_e2e.sh runs those).
# Usage: ios/scripts/run_tests.sh [--unit-only] [simulator-udid]
set -euo pipefail

cd "$(dirname "$0")/.."
ONLY=()
if [[ "${1:-}" == "--unit-only" ]]; then
  ONLY=(-only-testing:GrammarCheckerTests)
  shift
fi
DEVICE="${1:-${SIMULATOR_ID:-F4469AD6-6F74-46D3-85F2-E93EA71402B5}}"
if ! xcrun simctl list devices available | grep -q "$DEVICE"; then
  # Elsewhere (CI), use the newest available iPhone simulator.
  DEVICE="$(xcrun simctl list devices available -j | python3 -c 'import json, sys
devices = [d for runtime, ds in sorted(json.load(sys.stdin)["devices"].items()) if "iOS" in runtime
           for d in ds if d["name"].startswith("iPhone")]
print(devices[-1]["udid"])')"
fi
echo "Simulator: $DEVICE"
DD=build/test-dd
RESULTS=build/test-results.xcresult

xcodegen generate >/dev/null
xcrun simctl boot "$DEVICE" 2>/dev/null || true
xcrun simctl bootstatus "$DEVICE" -b >/dev/null
# The keyboard tests need the software keyboard.
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences HardwareKeyboardLastSeen -bool NO
xcrun simctl spawn "$DEVICE" defaults write com.apple.keyboard.preferences AutomaticMinimizationEnabled -bool NO

rm -rf "$RESULTS"
STATUS=0
xcodebuild test -project GrammarCheckerIOS.xcodeproj -scheme GrammarCheckerApp \
  -destination "id=$DEVICE" -derivedDataPath "$DD" -enableCodeCoverage YES \
  -resultBundlePath "$RESULTS" -collect-test-diagnostics never \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= ${ONLY[@]+"${ONLY[@]}"} \
  | grep -E "error:|Test Case .* (passed|failed)|Executed [0-9]+ tests|\*\* TEST" || STATUS=$?
xcrun xccov view --report --only-targets "$RESULTS"
xcrun xcresulttool get test-results summary --path "$RESULTS" --compact 2>/dev/null \
  | python3 -c 'import json, sys
s = json.load(sys.stdin)
print("%d passed, %d failed, %d skipped" % (s["passedTests"], s["failedTests"], s["skippedTests"]))
sys.exit(1 if s["failedTests"] or s["result"] != "Passed" else 0)'
exit $STATUS
