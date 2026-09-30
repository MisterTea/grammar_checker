#!/bin/zsh
# Usage: run_round.sh ROUND SPLIT PER_CLASS PROMPT...
set -u
round=$1 split=$2 per_class=$3
shift 3
cd "$(dirname "$0")/../../.."
mkdir -p "runs/joint-search/gguf/${round}"
for prompt in "$@"; do
  name=${prompt:t:r}
  out=runs/joint-search/gguf/${round}/${name}-${split}
  [[ -f $out/report.json ]] && continue
  uv run python batch_checker/run_joint_candidate.py "$prompt" --split "$split" \
    --per-class "$per_class" --batch-size 8 --port 8002 --output-root "$out" \
    > "$out.log" 2>&1 || true
done
for prompt in "$@"; do
  name=${prompt:t:r}
  python3 - "runs/joint-search/gguf/${round}/${name}-${split}/report.json" "$name" <<'EOF'
import json, sys
r = json.load(open(sys.argv[1]))
c = r["categories"]
print(f"{sys.argv[2]:24} macro {r['macro_f0_5']:.4f}  cleanFPR {r['clean_false_positive_rate']:.3f}  "
      f"spell {c['spelling']['f0_5']:.3f} gram {c['grammar']['f0_5']:.3f} style {c['style']['f0_5']:.3f}  "
      f"chars {r.get('mean_response_chars', 0):.0f}")
EOF
done
