#!/usr/bin/env bash
# Runs the macOS unit tests with coverage and prints per-file line coverage.
# run_system_tests.sh drives the built app through Accessibility.
set -euo pipefail

cd "$(dirname "$0")/.."
RESULTS=build/unit-results.xcresult

xcodegen generate >/dev/null
rm -rf "$RESULTS"
STATUS=0
xcodebuild test -project GrammarCheckerMac.xcodeproj -scheme GrammarCheckerMac \
  -destination 'platform=macOS' -derivedDataPath build/unit-dd -enableCodeCoverage YES \
  -resultBundlePath "$RESULTS" CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual \
  | grep -E "error:|Test Case .* failed|Executed [0-9]+ tests|\*\* TEST" || STATUS=$?
python3 ../scripts/coverage_report.py xcresult "$RESULTS" GrammarChecker.app
exit $STATUS
