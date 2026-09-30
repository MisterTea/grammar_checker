#!/bin/zsh
# Starts llama-server exactly as the macOS app does (`LlamaServerRuntime`),
# for Android emulator debug builds when the macOS app is not running.
# The emulator reaches it at http://10.0.2.2:39281.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SERVER="${ROOT}/macos/Resources/Tools/llama-server"
[[ -x "${SERVER}" ]] || SERVER="/Applications/GrammarChecker.app/Contents/Resources/Tools/llama-server"
GGUF="${GEMMA_GGUF:-$HOME/Library/Application Support/GrammarChecker/gemma-4-E2B-it-Q4_K_M.gguf}"
URL="https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/0314792d7f1f7e229411f620751375812bb9faf2/gemma-4-E2B-it-Q4_K_M.gguf"

if curl -sf http://127.0.0.1:39281/health >/dev/null; then
  echo "llama-server is already running on port 39281"
  exit 0
fi
if [[ ! -f "${GGUF}" ]]; then
  mkdir -p "$(dirname "${GGUF}")"
  curl -L --fail -C - -o "${GGUF}" "${URL}"
fi
exec "${SERVER}" --model "${GGUF}" --host 127.0.0.1 --port 39281 \
  --ctx-size 8192 --n-gpu-layers 99 --parallel 2 --jinja --log-disable
