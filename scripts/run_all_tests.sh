#!/usr/bin/env bash
# Runs every test suite and prints a pass/fail summary. Keeps going after a
# failure so one run reports everything.
#   scripts/run_all_tests.sh [--live] [python] [macos] [ios] [android]
# With no platform names, runs them all. --live adds the tests that need
# the real Gemma 4 E2B model (macOS llama-server, iOS simulator model,
# Android AICore or host llama-server).
set -uo pipefail

cd "$(dirname "$0")/.."
LIVE=()
PLATFORMS=()
for arg in "$@"; do
  case "$arg" in
    --live) LIVE=(--live) ;;
    python|macos|ios|android) PLATFORMS+=("$arg") ;;
    *) echo "usage: $0 [--live] [python] [macos] [ios] [android]" >&2; exit 2 ;;
  esac
done
[[ ${#PLATFORMS[@]} == 0 ]] && PLATFORMS=(python macos ios android)

SUMMARY=()
FAILED=0
step() {
  local name="$1"
  shift
  echo
  echo "=== $name ==="
  local start=$SECONDS
  if "$@"; then
    SUMMARY+=("PASS  $name ($((SECONDS - start))s)")
  else
    SUMMARY+=("FAIL  $name ($((SECONDS - start))s)")
    FAILED=1
  fi
}

for platform in "${PLATFORMS[@]}"; do
  case "$platform" in
    python)
      step "Python unit tests" uv run python -m unittest \
        batch_checker.test_prompt_parity batch_checker.test_benchmark_joint batch_checker.test_benchmark_style
      ;;
    macos)
      step "macOS unit tests" macos/scripts/run_tests.sh
      step "macOS system tests" macos/scripts/run_system_tests.sh ${LIVE[@]+"${LIVE[@]}"}
      ;;
    ios)
      step "iOS unit and UI tests" ios/scripts/run_tests.sh
      [[ ${#LIVE[@]} == 1 ]] && step "iOS live model tests" ios/scripts/run_e2e.sh
      ;;
    android)
      step "Android unit and system tests" android/scripts/run_tests.sh ${LIVE[@]+"${LIVE[@]}"}
      ;;
  esac
done

echo
echo "=== Summary ==="
printf '%s\n' "${SUMMARY[@]}"
exit $FAILED
