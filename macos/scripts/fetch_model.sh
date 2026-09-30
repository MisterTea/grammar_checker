#!/bin/zsh
set -euo pipefail

MODEL_NAME="gemma-4-E2B-it-Q4_K_M.gguf"
REVISION="0314792d7f1f7e229411f620751375812bb9faf2"
URL="https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/${REVISION}/${MODEL_NAME}"
EXPECTED="740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8"
DEST="${HOME}/Library/Application Support/GrammarChecker/${MODEL_NAME}"
PART="${DEST}.part"

mkdir -p "$(dirname "${DEST}")"
rm -f "${PART}"
curl --fail --location "${URL}" > "${PART}"
ACTUAL="$(shasum -a 256 "${PART}" | awk '{print $1}')"
if [[ "${ACTUAL}" != "${EXPECTED}" ]]; then
  rm -f "${PART}"
  echo "Checksum mismatch: expected ${EXPECTED}, got ${ACTUAL}" >&2
  exit 1
fi
mv -f "${PART}" "${DEST}"
echo "Verified model installed at ${DEST}"
