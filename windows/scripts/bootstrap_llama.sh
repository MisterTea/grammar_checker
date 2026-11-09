#!/usr/bin/env bash
# Downloads and verifies the prebuilt llama.cpp server for Windows into
# windows/build/llama. Release b11153 is the closest published build to the
# commit the macOS and iOS apps pin (b11151 has no release).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RELEASE="b11153"
ASSET="llama-${RELEASE}-bin-win-vulkan-x64.zip"
SHA256="68925200a1a7543adb83c5dabb4611f4e205e6af10f1b13b7f61604a105bc892"
DESTINATION="${ROOT}/build/llama"
ARCHIVE="${ROOT}/build/${ASSET}"

if [[ -f "${DESTINATION}/llama-server.exe" && -f "${DESTINATION}/.release" \
      && "$(cat "${DESTINATION}/.release")" == "${RELEASE}" ]]; then
  exit 0
fi

mkdir -p "${ROOT}/build"
if [[ ! -f "${ARCHIVE}" ]]; then
  curl --fail --location --retry 3 --output "${ARCHIVE}.part" \
    "https://github.com/ggml-org/llama.cpp/releases/download/${RELEASE}/${ASSET}"
  mv "${ARCHIVE}.part" "${ARCHIVE}"
fi

if command -v sha256sum >/dev/null; then
  ACTUAL="$(sha256sum "${ARCHIVE}" | cut -d' ' -f1)"
else
  ACTUAL="$(shasum -a 256 "${ARCHIVE}" | cut -d' ' -f1)"
fi
if [[ "${ACTUAL}" != "${SHA256}" ]]; then
  echo "${ASSET} has checksum ${ACTUAL}, expected ${SHA256}" >&2
  rm -f "${ARCHIVE}"
  exit 1
fi

rm -rf "${DESTINATION}"
mkdir -p "${DESTINATION}"
unzip -q -o "${ARCHIVE}" -d "${DESTINATION}"
if [[ ! -f "${DESTINATION}/llama-server.exe" ]]; then
  echo "${ASSET} has no llama-server.exe" >&2
  exit 1
fi
echo "${RELEASE}" > "${DESTINATION}/.release"
