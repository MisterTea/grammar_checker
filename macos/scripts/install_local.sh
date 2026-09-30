#!/bin/zsh
# Builds a Release app, signs it with a stable local identity (see
# local_signing.sh), and installs it in /Applications.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/scripts/local_signing.sh"
DERIVED="${ROOT}/build/release-dd"
BUILT="${DERIVED}/Build/Products/Release/GrammarChecker.app"
DEST="/Applications/GrammarChecker.app"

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

osascript -e 'tell application id "com.mistertea.grammarchecker.macos" to quit' 2>/dev/null || true
for _ in {1..50}; do
  pgrep -f "${DEST}/Contents/MacOS/" >/dev/null || break
  sleep 0.2
done
rm -rf "${DEST}"
ditto "${BUILT}" "${DEST}"
codesign -dr - "${DEST}" 2>&1 | tail -n 1
echo "Installed ${DEST}"
open "${DEST}"
