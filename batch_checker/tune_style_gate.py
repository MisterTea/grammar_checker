"""Grid-searches the apps' style filter over saved two-call outputs.

Re-scores ``corrections.jsonl`` and ``style.jsonl`` from
``run_platform_joint.py`` for each style confidence threshold and variant of
the material-style check, without new model calls. Rows are ranked by the
joint ``objective`` (macro F0.5, penalized above 5% clean false positives).

    uv run python batch_checker/tune_style_gate.py EXAMPLES.jsonl RUN_DIR
"""

import argparse
import json
from itertools import product
from pathlib import Path

import benchmark_joint
import benchmark_style
from benchmark_joint import combine_rows, score_rows
from benchmark_style import (
    CORRECTION_CATEGORIES,
    STYLE_CATEGORIES,
    read_examples,
    read_jsonl,
)

THRESHOLDS = (0.80, 0.85, 0.88, 0.90, 0.92, 0.94, 0.95, 0.96, 0.97)


def shortens(source: str, replacement: str) -> bool:
    return (
        len(replacement.split()) < len(source.split())
        or len(source) - len(replacement) >= 5
    )


GATES = {
    "current": benchmark_style.material_style_edit,
    "none": lambda source, replacement, rationale: True,
    "size-only": lambda source, replacement, rationale: (
        len(source.split()) != len(replacement.split())
        or len(source) - len(replacement) >= 5
        or len(source) >= 24
    ),
    "shortens": lambda source, replacement, rationale: shortens(source, replacement),
    "shortens-or-long": lambda source, replacement, rationale: (
        shortens(source, replacement) or len(source) >= 40
    ),
}


def thresholded(rows: list[dict], threshold: float) -> list[dict]:
    """Style rows keeping only style edits at or above `threshold`, raised to
    confidence 1.0 so the scorer's built-in 0.90 cut does not apply."""
    kept = []
    for row in rows:
        try:
            response = benchmark_style.parse_json_response(row["raw"])
        except (json.JSONDecodeError, ValueError):
            kept.append(row)
            continue
        edits = []
        for edit in response["edits"]:
            try:
                confidence = float(edit.get("confidence", 0))
            except (AttributeError, TypeError, ValueError):
                continue
            if confidence >= threshold:
                edits.append({**edit, "confidence": 1.0})
        kept.append({**row, "raw": json.dumps({"edits": edits})})
    return kept


def style_after_clean_corrections(corrections, style, text):
    """Style edits only when the corrections call found nothing to fix."""
    accepted = benchmark_style.accepted_edits(corrections, text, CORRECTION_CATEGORIES)
    if accepted:
        return accepted
    return benchmark_style.accepted_edits(style, text, STYLE_CATEGORIES)


def evaluate(examples, corrections, style, threshold, gate, exclusive=False):
    original = benchmark_style.material_style_edit, benchmark_joint.two_call_edits
    benchmark_style.material_style_edit = GATES[gate]
    if exclusive:
        benchmark_joint.two_call_edits = style_after_clean_corrections
    try:
        predictions = combine_rows(examples, corrections, thresholded(style, threshold))
    finally:
        benchmark_style.material_style_edit, benchmark_joint.two_call_edits = original
    return score_rows(examples, predictions)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--corrections", type=Path, help="Defaults to RUN_DIR/corrections.jsonl")
    parser.add_argument("--top", type=int, default=12)
    parser.add_argument("--thresholds", type=float, nargs="+", default=THRESHOLDS)
    parser.add_argument("--json", type=Path, help="Write every grid row here.")
    args = parser.parse_args()

    examples = read_examples(args.examples)
    ids = {example.id for example in examples}
    corrections = [row for row in read_jsonl(args.corrections or args.run_dir / "corrections.jsonl") if row["id"] in ids]
    style = [row for row in read_jsonl(args.run_dir / "style.jsonl") if row["id"] in ids]
    results = []
    for gate, exclusive, threshold in product(GATES, (False, True), args.thresholds):
        report = evaluate(examples, corrections, style, threshold, gate, exclusive)
        categories = report["categories"]
        results.append({
            "gate": gate + ("+excl" if exclusive else ""),
            "threshold": threshold,
            "objective": report["objective"],
            "macro_f0_5": report["macro_f0_5"],
            "style_f0_5": categories["style"]["f0_5"],
            "style_precision": categories["style"]["precision"],
            "style_recall": categories["style"]["recall"],
            "grammar_f0_5": categories["grammar"]["f0_5"],
            "clean_fpr": report["clean_false_positive_rate"],
        })
    results.sort(key=lambda row: (row["clean_fpr"] <= 0.05, row["style_f0_5"], row["objective"]), reverse=True)
    print(f"{'gate':17} {'thr':>5} {'styleF':>6} {'P':>5} {'R':>5} {'clean':>6} {'macro':>6} {'obj':>6}")
    for row in results[: args.top]:
        print(
            f"{row['gate']:17} {row['threshold']:5.2f} {row['style_f0_5']:6.3f} "
            f"{row['style_precision']:5.2f} {row['style_recall']:5.2f} {row['clean_fpr']:6.1%} "
            f"{row['macro_f0_5']:6.3f} {row['objective']:6.3f}"
        )
    if args.json:
        args.json.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
