#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_ROOT="${ROOT}/.build"
SOURCE="${BUILD_ROOT}/llama.cpp"
PIN="bd4f514db14d87fded667787a7a963bfbaa98e89"

mkdir -p "${BUILD_ROOT}" "${ROOT}/Resources/Tools" "${ROOT}/Frameworks"
if [[ ! -d "${SOURCE}/.git" ]]; then
  git clone --filter=blob:none https://github.com/ggml-org/llama.cpp.git "${SOURCE}"
fi

git -C "${SOURCE}" fetch --depth 1 origin "${PIN}"
git -C "${SOURCE}" checkout --detach "${PIN}"

# Static libraries and no OpenSSL keep the bundled server self-contained: it
# only serves loopback HTTP and must not load dylibs from this build tree or
# Homebrew once installed.
cmake -S "${SOURCE}" -B "${BUILD_ROOT}/llama-server-static" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLAMA_OPENSSL=OFF \
  -DLLAMA_BUILD_SERVER=ON \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON
cmake --build "${BUILD_ROOT}/llama-server-static" --config Release --target llama-server -j "$(sysctl -n hw.logicalcpu)"
SERVER="${BUILD_ROOT}/llama-server-static/bin/llama-server"
if otool -L "${SERVER}" | tail -n +2 | grep -Ev '^\s+(/System/Library/|/usr/lib/)'; then
  echo "llama-server links non-system libraries; refusing to bundle it" >&2
  exit 1
fi
cp "${SERVER}" "${ROOT}/Resources/Tools/llama-server"
chmod +x "${ROOT}/Resources/Tools/llama-server"

if [[ "${1:-}" == "--xcframework" ]]; then
  (
    cd "${SOURCE}"
    ./build-xcframework.sh
    rm -rf "${ROOT}/Frameworks/llama.xcframework"
    ditto build-apple/llama.xcframework "${ROOT}/Frameworks/llama.xcframework"
  )
fi

echo "Pinned llama.cpp server installed at macos/Resources/Tools/llama-server"
