#!/bin/zsh
# Builds a Release app, signs it with a stable local identity (see
# local_signing.sh), and installs it in /Applications.
set -euo pipefail

source "$(dirname "$0")/build_release.sh"
DEST="/Applications/GrammarChecker.app"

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
