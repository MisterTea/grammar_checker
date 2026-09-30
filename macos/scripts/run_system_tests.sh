#!/bin/zsh
# Builds a coverage-instrumented Debug GrammarChecker and the fixture app,
# then runs the end-to-end scenarios in SystemTests/main.swift.
#
#   scripts/run_system_tests.sh [--live] [--filter NAME]
#
# Scripted mode (the default) replaces the model with canned replies, so it
# is fast and deterministic. --live uses the downloaded Gemma model instead.
# The installed GrammarChecker is quit for the run and reopened afterwards.
# The terminal needs Accessibility permission, and the app is signed with the
# local identity so the installed app's Accessibility grant applies to it.
# SKIP_BUILD=1 reuses the previous build.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/scripts/local_signing.sh"
DERIVED="${ROOT}/build/system-dd"
PRODUCTS="${DERIVED}/Build/Products/Debug"
WORK="${ROOT}/build/system-tests/$(date +%Y%m%d-%H%M%S)"
DRIVER="${ROOT}/build/system-tests/driver"
mkdir -p "${WORK}/coverage"

cd "${ROOT}"
APP="${PRODUCTS}/GrammarChecker.app"
FIXTURE="${PRODUCTS}/GrammarCheckerFixture.app"
if [[ -z "${SKIP_BUILD:-}" ]]; then
xcodegen generate >/dev/null
COVERAGE_FLAGS=(
  'OTHER_SWIFT_FLAGS=$(inherited) -profile-generate -profile-coverage-mapping'
  'OTHER_LDFLAGS=$(inherited) -fprofile-instr-generate'
)
for scheme in GrammarCheckerMac GrammarCheckerFixture; do
  xcodebuild -project GrammarCheckerMac.xcodeproj -scheme "${scheme}" -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "${DERIVED}" "${COVERAGE_FLAGS[@]}" build \
    | grep -E 'error:|\*\* BUILD FAILED' || true
done
[[ -d "${APP}" && -d "${FIXTURE}" ]] || { echo "Build failed" >&2; exit 1; }

ensure_signing_identity
sign_grammar_checker "${APP}" Resources/GrammarCheckerMac.entitlements
fi

swiftc -O SystemTests/main.swift -o "${DRIVER}"

# Test copies left by an interrupted run hold the single-instance lock.
stop_test_apps() {
  pkill -f "${PRODUCTS}/GrammarChecker.app/Contents/MacOS/GrammarChecker" 2>/dev/null || true
  pkill -f "${PRODUCTS}/GrammarCheckerFixture.app/Contents/MacOS/" 2>/dev/null || true
  for _ in {1..50}; do
    pgrep -f "${PRODUCTS}/GrammarChecker" >/dev/null || break
    sleep 0.2
  done
}
stop_test_apps

INSTALLED_RUNNING=0
if pgrep -f "/Applications/GrammarChecker.app/Contents/MacOS/GrammarChecker" >/dev/null; then
  INSTALLED_RUNNING=1
  osascript -e 'tell application "/Applications/GrammarChecker.app" to quit' 2>/dev/null || true
  for _ in {1..50}; do
    pgrep -f "/Applications/GrammarChecker.app/Contents/MacOS/" >/dev/null || break
    sleep 0.2
  done
fi
restore() {
  trap - EXIT INT TERM HUP
  stop_test_apps
  if (( INSTALLED_RUNNING )); then open /Applications/GrammarChecker.app; fi
}
trap restore EXIT
trap 'restore; exit 130' INT TERM HUP

STATUS=0
"${DRIVER}" --app "${APP}" --fixture "${FIXTURE}" --work "${WORK}" "$@" || STATUS=$?

PROFILES=("${WORK}"/coverage/*.profraw(N))
if (( ${#PROFILES} )); then
  xcrun llvm-profdata merge -sparse "${PROFILES[@]}" -o "${WORK}/coverage/app.profdata"
  xcrun llvm-cov report "${APP}/Contents/MacOS/GrammarChecker.debug.dylib" \
    -instr-profile "${WORK}/coverage/app.profdata" 2>/dev/null \
    || xcrun llvm-cov report "${APP}/Contents/MacOS/GrammarChecker" \
      -instr-profile "${WORK}/coverage/app.profdata"
fi
echo "Results: ${WORK}/junit.xml"
exit ${STATUS}
