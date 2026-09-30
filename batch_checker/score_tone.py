"""Scores a two-call run on the style-tone benchmark.

Merges ``corrections.jsonl`` and ``style.jsonl`` as the apps do and counts
an example as flagged only when a style (yellow) edit is shown; spelling and
grammar fixes such as "u" -> "you" do not count as tone suggestions. Reports
precision, recall and F0.5 per style type and the false-positive rate on
sentences that already have the right tone.

    uv run python batch_checker/score_tone.py \\
      datasets/style-benchmarks/style-tone/dev.jsonl runs/style-tone/baseline-dev
"""

import argparse
import json
from collections import Counter
from pathlib import Path

from benchmark_joint import combine_rows
from benchmark_style import f_score, read_examples, read_jsonl


def score(examples, predictions) -> dict:
    by_id = {example.id: example for example in examples}
    counts: dict[str, Counter] = {}
    for prediction in predictions:
        example = by_id[prediction["id"]]
        flagged = any(edit["category"] == "style" for edit in prediction["edits"])
        any_edit = bool(prediction["edits"])
        counter = counts.setdefault(example.dataset, Counter())
        if example.should_suggest:
            counter["tp" if flagged else "fn"] += 1
            counter["positives_any_edit"] += any_edit
        else:
            counter["fp" if flagged else "tn"] += 1
            counter["negatives_any_edit"] += any_edit
    report = {}
    for dataset, counter in sorted(counts.items()) + [("all", sum(counts.values(), Counter()))]:
        precision = counter["tp"] / (counter["tp"] + counter["fp"]) if counter["tp"] + counter["fp"] else 0.0
        recall = counter["tp"] / (counter["tp"] + counter["fn"]) if counter["tp"] + counter["fn"] else 0.0
        negatives = counter["fp"] + counter["tn"]
        report[dataset] = {
            **counter,
            "precision": precision,
            "recall": recall,
            "f0_5": f_score(precision, recall, beta=0.5),
            "false_positive_rate": counter["fp"] / negatives if negatives else 0.0,
            "negatives_any_edit_rate": counter["negatives_any_edit"] / negatives if negatives else 0.0,
        }
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--corrections", type=Path, help="Defaults to RUN_DIR/corrections.jsonl")
    args = parser.parse_args()

    examples = read_examples(args.examples)
    corrections = read_jsonl(args.corrections or args.run_dir / "corrections.jsonl")
    style = read_jsonl(args.run_dir / "style.jsonl")
    ids = {row["id"] for row in corrections} & {row["id"] for row in style}
    examples = [example for example in examples if example.id in ids]
    report = score(examples, combine_rows(examples, corrections, style))
    (args.run_dir / "tone.report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"{'type':11} {'F0.5':>6} {'P':>6} {'R':>6} {'FPR':>6} {'neg any-edit':>13}")
    for dataset, row in report.items():
        print(
            f"{dataset:11} {row['f0_5']:6.3f} {row['precision']:6.2f} {row['recall']:6.2f} "
            f"{row['false_positive_rate']:6.1%} {row['negatives_any_edit_rate']:13.1%}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
