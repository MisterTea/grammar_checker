#!/bin/zsh
# Sourced by install_local.sh and package_release.sh. Builds a Release app
# signed with the local identity (see local_signing.sh) and sets BUILT.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/scripts/local_signing.sh"
DERIVED="${ROOT}/build/release-dd"
BUILT="${DERIVED}/Build/Products/Release/GrammarChecker.app"

ensure_signing_identity

cd "${ROOT}"
xcodebuild -project GrammarCheckerMac.xcodeproj -scheme GrammarCheckerMac \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "${DERIVED}" build | grep -E 'error:|\*\* BUILD'

SERVER="${BUILT}/Contents/Resources/Tools/llama-server"
if [[ -x "${SERVER}" ]] && otool -L "${SERVER}" | tail -n +2 | grep -Ev '^\s+(/System/Library/|/usr/lib/)'; then
  echo "llama-server links non-system libraries; rerun scripts/bootstrap_llama.sh" >&2
  exit 1
fi
sign_grammar_checker "${BUILT}" Resources/GrammarCheckerMac.entitlements
