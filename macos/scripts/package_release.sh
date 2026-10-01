#!/bin/zsh
# Builds a Release app and packages it as a drag-to-Applications disk image.
# Usage: scripts/package_release.sh [output-dir]
set -euo pipefail

OUT="${${1:-$(dirname "$0")/../build/dist}:A}"
source "$(dirname "$0")/build_release.sh"

VERSION="$(defaults read "${BUILT}/Contents/Info.plist" CFBundleShortVersionString)"
DMG="${OUT}/GrammarChecker-macOS-${VERSION}.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE}"' EXIT

ditto "${BUILT}" "${STAGE}/GrammarChecker.app"
ln -s /Applications "${STAGE}/Applications"
mkdir -p "${OUT}"
rm -f "${DMG}"
hdiutil create -volname GrammarChecker -srcfolder "${STAGE}" -fs HFS+ \
  -format UDZO -ov "${DMG}" >/dev/null
hdiutil verify "${DMG}" >/dev/null
echo "Packaged ${DMG}"
