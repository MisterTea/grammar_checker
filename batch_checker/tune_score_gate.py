"""Picks thresholds on Gemma's quality scores to gate style edits.

A style edit from the style call is kept only when at least one gated score
(from ``score_style.py``) is below its threshold. Prints each score's AUC for
wordy (style) versus polished sentences, then searches single scores and
pairs of scores for the best style F0.5 at no more than 5% clean false
positives. ``--apply`` re-scores a saved configuration on another split.

    uv run python batch_checker/tune_score_gate.py runs/style-search/examples.jsonl \\
      runs/style-search/scores.jsonl runs/style-search/c5_clarity \\
      --corrections runs/style-search/base/corrections.jsonl --save gate.json
"""

import argparse
import json
from itertools import combinations, product
from pathlib import Path

from benchmark_style import read_examples, read_jsonl
from tune_style_gate import evaluate

FILTERS = (("current", 0.90), ("none", 0.0))


def auc(positives: list[float], negatives: list[float]) -> float:
    """P(a random positive scores lower than a random negative)."""
    if not positives or not negatives:
        return float("nan")
    wins = sum((p < n) + 0.5 * (p == n) for p in positives for n in negatives)
    return wins / (len(positives) * len(negatives))


def gated(style: list[dict], scores: dict, gate: dict[str, float]) -> list[dict]:
    rows = []
    for row in style:
        values = scores.get(row["id"], {})
        fires = any(values.get(metric, 5.0) < limit for metric, limit in gate.items())
        rows.append(row if fires else {**row, "raw": '{"edits":[]}'})
    return rows


def run(examples, corrections, style, scores, gate, filter_name, threshold):
    report = evaluate(examples, corrections, gated(style, scores, gate), threshold, filter_name)
    return {
        "gate": gate,
        "filter": filter_name,
        "threshold": threshold,
        "style_f0_5": report["categories"]["style"]["f0_5"],
        "style_precision": report["categories"]["style"]["precision"],
        "style_recall": report["categories"]["style"]["recall"],
        "clean_fpr": report["clean_false_positive_rate"],
        "macro_f0_5": report["macro_f0_5"],
    }


def show(row: dict) -> str:
    gate = " or ".join(f"{metric}<{limit:.2f}" for metric, limit in row["gate"].items())
    return (
        f"{gate:45} {row['filter']:7} styleF {row['style_f0_5']:.3f} "
        f"P {row['style_precision']:.2f} R {row['style_recall']:.2f} "
        f"clean {row['clean_fpr']:.1%} macro {row['macro_f0_5']:.3f}"
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("scores", type=Path)
    parser.add_argument("run_dir", type=Path, help="Directory with the style call's style.jsonl")
    parser.add_argument("--corrections", type=Path)
    parser.add_argument("--save", type=Path, help="Write the best feasible configurations here.")
    parser.add_argument("--apply", type=Path, help="Score saved configurations instead of searching.")
    args = parser.parse_args()

    examples = read_examples(args.examples)
    ids = {example.id for example in examples}
    corrections = [row for row in read_jsonl(args.corrections or args.run_dir / "corrections.jsonl") if row["id"] in ids]
    style = [row for row in read_jsonl(args.run_dir / "style.jsonl") if row["id"] in ids]
    scores = {row["id"]: row["scores"] for row in read_jsonl(args.scores) if row["id"] in ids}

    if args.apply:
        for config in json.loads(args.apply.read_text(encoding="utf-8")):
            print(show(run(examples, corrections, style, scores, config["gate"], config["filter"], config["threshold"])))
        return 0

    metrics = sorted({metric for values in scores.values() for metric in values})
    wordy = [example.id for example in examples if example.expected_intent == "style"]
    polished = [example.id for example in examples if example.expected_intent == "none" and example.dataset.startswith("concise")]
    others = [example.id for example in examples if example.expected_intent != "style"]
    print("AUC (wordy scored lower than): polished Concise-Lite | all non-style")
    for metric in metrics:
        values = lambda group: [scores[i][metric] for i in group if metric in scores.get(i, {})]
        print(f"  {metric:16} {auc(values(wordy), values(polished)):.3f} | {auc(values(wordy), values(others)):.3f}")

    limits = {
        metric: sorted({round(values[metric], 2) for values in scores.values() if metric in values})
        for metric in metrics
    }
    grid = {
        metric: [values[int(len(values) * q)] for q in (0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9)] + [5.01]
        for metric, values in limits.items()
    }
    results = []
    for filter_name, threshold in FILTERS:
        for metric in metrics:
            for limit in grid[metric]:
                results.append(run(examples, corrections, style, scores, {metric: limit}, filter_name, threshold))
        for first, second in combinations(metrics, 2):
            for a, b in product(grid[first][:6], grid[second][:6]):
                results.append(run(examples, corrections, style, scores, {first: a, second: b}, filter_name, threshold))
    feasible = sorted(
        (row for row in results if row["clean_fpr"] <= 0.05),
        key=lambda row: row["style_f0_5"], reverse=True,
    )
    print("\nBest at <= 5% clean false positives:")
    for row in feasible[:10]:
        print("  " + show(row))
    if args.save:
        args.save.write_text(json.dumps(feasible[:10], indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
