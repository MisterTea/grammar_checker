#!/bin/zsh
# Run the shipped two-call pipeline on the standard GEC benchmarks with the macOS
# app's GGUF model and llama.cpp build, restarting the server after failures.
set -u
cd "$(dirname "$0")/.."
PORT=${PORT:-8002}
OUT=${OUT:-runs/benchmarks/e4b-two-call}
MODEL="$HOME/Library/Application Support/GrammarChecker/gemma-4-E4B-it-Q4_K_M.gguf"
mkdir -p "$OUT"

start_server() {
  macos/Resources/Tools/llama-server --model "$MODEL" --host 127.0.0.1 \
    --port "$PORT" --jinja --parallel 8 --ctx-size 16384 >> "$OUT/server.log" 2>&1 &
  SERVER=$!
  for _ in {1..60}; do
    curl -sf "localhost:$PORT/health" >/dev/null && return 0
    sleep 2
  done
  return 1
}

for bench in conll14 jfleg cweb-g cweb-s bea60k; do
  limit=$(( $(wc -l < "datasets/benchmarks/$bench/source.txt") ))
  (( limit > 5000 )) && limit=5000
  until [[ -f "$OUT/$bench.txt" && $(wc -l < "$OUT/$bench.txt") -ge $limit ]]; do
    if start_server; then
      uv run python batch_checker/benchmark_gec.py run "$bench" --backend vllm-mlx \
        --profile structured --model gguf --vllm-host "http://127.0.0.1:$PORT" \
        --batch-size 8 --max-tokens 384 --limit "$limit" --output "$OUT/$bench.txt" \
        --resume >> "$OUT/$bench.log" 2>&1
    fi
    kill "$SERVER" 2>/dev/null
    wait "$SERVER" 2>/dev/null
    [[ -f "$OUT/$bench.txt" && $(wc -l < "$OUT/$bench.txt") -ge $limit ]] || sleep 10
  done
  uv run python batch_checker/benchmark_gec.py score "$bench" "$OUT/$bench.txt" \
    > "$OUT/$bench.score.txt" 2>&1
done
echo "done"
