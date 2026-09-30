#!/bin/zsh
# Runs the joint benchmark through the iOS app's shared Swift inference code,
# compiled for macOS against the same pinned llama.cpp (Metal, as on iPhone).
# The simulator's CPU-only path is too slow for hundreds of examples.
# Usage: ios/scripts/run_benchmark.sh EXAMPLES.jsonl OUTPUT_DIR
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOURCE="${ROOT}/macos/.build/llama.cpp"
FRAMEWORKS="${ROOT}/ios/build/benchmark/macos-llama"
BINARY="${ROOT}/ios/build/benchmark/GrammarBenchmark"
MODEL="${GEMMA_GGUF:-$HOME/Library/Application Support/GrammarChecker/gemma-4-E2B-it-Q4_K_M.gguf}"

if [[ ! -d "${FRAMEWORKS}/llama.framework" ]]; then
  PIN="$(sed -n 's/^PIN="\(.*\)"$/\1/p' "${ROOT}/macos/scripts/bootstrap_llama.sh")"
  git -C "${SOURCE}" checkout --detach "${PIN}"
  (cd "${SOURCE}" && ./build-xcframework.sh macos)
  mkdir -p "${FRAMEWORKS}"
  ditto "${SOURCE}/build-apple/llama.xcframework/macos-arm64_x86_64/llama.framework" \
    "${FRAMEWORKS}/llama.framework"
fi

mkdir -p "$(dirname "${BINARY}")"
swiftc -O -F "${FRAMEWORKS}" -framework llama \
  -Xlinker -rpath -Xlinker "${FRAMEWORKS}" \
  "${ROOT}"/ios/Sources/Shared/*.swift "${ROOT}/ios/Benchmark/main.swift" \
  -o "${BINARY}"
"${BINARY}" "${MODEL}" "$1" "$2"
