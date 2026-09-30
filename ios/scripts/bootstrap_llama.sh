#!/bin/zsh
# Builds ios/Frameworks/llama.xcframework from the llama.cpp commit the macOS
# app's llama-server is pinned to, so both run the same inference code.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOURCE="${ROOT}/macos/.build/llama.cpp"
PIN="$(sed -n 's/^PIN="\(.*\)"$/\1/p' "${ROOT}/macos/scripts/bootstrap_llama.sh")"

if [[ ! -d "${SOURCE}/.git" ]]; then
  mkdir -p "$(dirname "${SOURCE}")"
  git clone --filter=blob:none https://github.com/ggml-org/llama.cpp.git "${SOURCE}"
fi
git -C "${SOURCE}" fetch --depth 1 origin "${PIN}"
git -C "${SOURCE}" checkout --detach "${PIN}"

(cd "${SOURCE}" && ./build-xcframework.sh ios-sim ios-device)
rm -rf "${ROOT}/ios/Frameworks/llama.xcframework"
mkdir -p "${ROOT}/ios/Frameworks"
ditto "${SOURCE}/build-apple/llama.xcframework" "${ROOT}/ios/Frameworks/llama.xcframework"
echo "Installed ios/Frameworks/llama.xcframework (llama.cpp ${PIN})"
