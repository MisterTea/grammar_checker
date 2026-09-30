#!/usr/bin/env bash
# Runs the Android unit tests and the instrumented system tests with
# coverage, then prints line coverage merged across both.
#   --unit-only   skip the device tests
#   --live        also run the overlay end-to-end test against AICore or the
#                 host llama-server (see start_host_llama.sh)
# Boots the first AVD headless when no device is connected.
set -euo pipefail

cd "$(dirname "$0")/.."
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
ADB="$SDK/platform-tools/adb"

UNIT_ONLY=0
LIVE=0
for arg in "$@"; do
  case "$arg" in
    --unit-only) UNIT_ONLY=1 ;;
    --live) LIVE=1 ;;
    *) echo "usage: $0 [--unit-only] [--live]" >&2; exit 2 ;;
  esac
done

CLASSES=com.mistertea.grammarchecker.OverlaySystemTest,com.mistertea.grammarchecker.GrammarCheckerUiTest
CLASSES+=,com.mistertea.grammarchecker.MainActivityTest,com.mistertea.grammarchecker.AiCoreGrammarCheckerTest
[[ $LIVE == 1 ]] && CLASSES+=,com.mistertea.grammarchecker.GrammarOverlayEndToEndTest

TASKS=(:app:testDebugUnitTest :app:createDebugUnitTestCoverageReport)
REPORTS=(app/build/reports/coverage/test/debug/report.xml)
if [[ $UNIT_ONLY == 0 ]]; then
  if ! "$ADB" get-state >/dev/null 2>&1; then
    AVD="${EMULATOR_AVD:-$("$SDK/emulator/emulator" -list-avds | head -1)}"
    echo "Booting $AVD"
    "$SDK/emulator/emulator" -avd "$AVD" -no-window -no-audio -no-boot-anim -no-snapshot-save \
      >/tmp/grammar-checker-emulator.log 2>&1 &
  fi
  "$ADB" wait-for-device shell 'while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 1; done'
  TASKS+=(:app:createDebugAndroidTestCoverageReport
    "-Pandroid.testInstrumentationRunnerArguments.class=$CLASSES")
  REPORTS+=(app/build/reports/coverage/androidTest/debug/connected/report.xml)
fi

STATUS=0
./gradlew --continue "${TASKS[@]}" 2>&1 | grep -vE '^w: |^> Task ' || STATUS=$?
python3 ../scripts/coverage_report.py jacoco "${REPORTS[@]}"
echo "Test reports: app/build/reports/tests/testDebugUnitTest/index.html, app/build/reports/androidTests/connected/debug/index.html"
exit $STATUS
