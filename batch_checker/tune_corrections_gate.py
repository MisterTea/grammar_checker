"""Grid-searches spelling and grammar thresholds over a saved corrections run.

Scores ``RUN_DIR/corrections.jsonl`` from ``run_platform_joint.py`` alone
(no style pass) for each threshold pair, without new model calls. Rows are
ranked by mean spelling/grammar F0.5, penalized above 5% clean false
positives.

    uv run python batch_checker/tune_corrections_gate.py EXAMPLES.jsonl RUN_DIR
"""

import argparse
import json
from collections import Counter
from itertools import product
from pathlib import Path

import benchmark_style
from benchmark_joint import combine_rows, score_rows
from benchmark_style import read_examples, read_jsonl

SPELLING = (0.80, 0.85, 0.90, 0.95, 0.98, 0.99)
GRAMMAR = (0.90, 0.95, 0.97, 0.98, 0.99, 0.995)
EMPTY = json.dumps({"edits": []})


def evaluate(examples, corrections, spelling: float, grammar: float) -> dict:
    saved = dict(benchmark_style.THRESHOLDS)
    benchmark_style.THRESHOLDS.update(spelling=spelling, grammar=grammar)
    try:
        style = [{"id": row["id"], "raw": EMPTY, "error": None} for row in corrections]
        report = score_rows(examples, combine_rows(examples, corrections, style))
    finally:
        benchmark_style.THRESHOLDS.update(saved)
    categories = report["categories"]
    fpr = report["clean_false_positive_rate"]
    mean = (categories["spelling"]["f0_5"] + categories["grammar"]["f0_5"]) / 2
    return {
        "spelling": spelling,
        "grammar": grammar,
        "spelling_f": categories["spelling"]["f0_5"],
        "grammar_f": categories["grammar"]["f0_5"],
        "grammar_p": categories["grammar"]["precision"],
        "grammar_r": categories["grammar"]["recall"],
        "clean_fpr": fpr,
        "objective": mean - 2 * max(0.0, fpr - 0.05),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--top", type=int, default=8)
    args = parser.parse_args()

    corrections = read_jsonl(args.run_dir / "corrections.jsonl")
    ids = {row["id"] for row in corrections}
    examples = [example for example in read_examples(args.examples) if example.id in ids]
    confidences = Counter()
    for row in corrections:
        try:
            for edit in json.loads(row["raw"]).get("edits", []):
                confidences[(edit.get("category"), edit.get("confidence"))] += 1
        except (json.JSONDecodeError, AttributeError):
            pass
    print("confidences:", confidences.most_common(10))
    rows = [evaluate(examples, corrections, s, g) for s, g in product(SPELLING, GRAMMAR)]
    rows.sort(key=lambda row: row["objective"], reverse=True)
    print(f"{'spell':>6} {'gram':>6} {'spF':>6} {'grF':>6} {'grP':>5} {'grR':>5} {'clean':>6} {'obj':>6}")
    for row in rows[: args.top]:
        print(
            f"{row['spelling']:6.3f} {row['grammar']:6.3f} {row['spelling_f']:6.3f} {row['grammar_f']:6.3f} "
            f"{row['grammar_p']:5.2f} {row['grammar_r']:5.2f} {row['clean_fpr']:6.1%} {row['objective']:6.3f}"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
