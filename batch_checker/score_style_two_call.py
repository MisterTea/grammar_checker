"""Scores a two-call (corrections + style) run on a style benchmark.

Merges ``corrections.jsonl`` and ``style.jsonl`` rows as the apps do
(``benchmark_joint.combine_rows``) and applies ``benchmark_style``'s scorer.
Only examples present in both files are scored, so a partial run is a smoke
test.

    uv run python batch_checker/score_style_two_call.py style-core \\
      runs/platforms/style-core
"""

import argparse
import json
from pathlib import Path

from benchmark_joint import combine_rows
from benchmark_style import DEFAULT_ROOT, read_examples, read_jsonl, score_predictions


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset")
    parser.add_argument("run_dir", type=Path)
    args = parser.parse_args()

    examples_path = DEFAULT_ROOT / args.dataset / "examples.jsonl"
    corrections = read_jsonl(args.run_dir / "corrections.jsonl")
    style = read_jsonl(args.run_dir / "style.jsonl")
    ids = {row["id"] for row in corrections} & {row["id"] for row in style}
    examples = [example for example in read_examples(examples_path) if example.id in ids]
    predictions = combine_rows(examples, corrections, style)
    predictions_path = args.run_dir / "two-call.predictions.jsonl"
    with predictions_path.open("w", encoding="utf-8") as handle:
        for row in predictions:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    score_predictions(examples_path, predictions_path, args.run_dir / "two-call.report.json")
    print(f"unparseable passes: {sum(len(row['unparseable']) for row in predictions)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
