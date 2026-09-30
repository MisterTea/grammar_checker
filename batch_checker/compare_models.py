"""Scores two-call runs from several models on the joint and tone tests.

Each run directory holds ``corrections.jsonl`` and ``style.jsonl`` from
``run_platform_joint.py``. A pass that failed permanently (for example a
guardrail refusal) counts as no edits for that pass only, as in the apps.

    uv run python batch_checker/compare_models.py \\
      --joint runs/style-search/test-examples.jsonl \\
      --tone datasets/style-benchmarks/style-tone/test.jsonl \\
      --run "E2B=runs/e2b-search/test-final,runs/e2b-search/tone-test-final" \\
      --run "Apple=runs/apple-fm/joint-test-e2b,runs/apple-fm/tone-test-e2b" \\
      --thresholds 0.98 0.95 0.90
"""

import argparse
from pathlib import Path

import benchmark_style
from benchmark_joint import combine_rows, parse_json_response, score_rows
from benchmark_style import read_examples, read_jsonl
from score_tone import score as score_tone


def load_pass(path: Path) -> tuple[list[dict], dict]:
    rows, stats = {}, {"permanent": 0, "failed": 0, "unparseable": 0}
    for row in read_jsonl(path):
        row = dict(row)
        error = row.get("error") or ""
        if error.startswith("PermanentError"):
            stats["permanent"] += 1
            row["raw"], row["error"] = '{"edits":[]}', None
        elif error:
            stats["failed"] += 1
        else:
            try:
                parse_json_response(row["raw"])
            except ValueError:
                stats["unparseable"] += 1
        rows[str(row["id"])] = row
    return list(rows.values()), stats


def run_stats(run_dir: Path) -> dict:
    stats = {}
    for name in ("corrections", "style"):
        for key, value in load_pass(run_dir / f"{name}.jsonl")[1].items():
            stats[key] = stats.get(key, 0) + value
    return stats


def combined(examples_path: Path, run_dir: Path) -> tuple[list, list[dict]]:
    corrections, _ = load_pass(run_dir / "corrections.jsonl")
    style, _ = load_pass(run_dir / "style.jsonl")
    ids = {row["id"] for row in corrections} & {row["id"] for row in style}
    examples = [example for example in read_examples(examples_path) if example.id in ids]
    return examples, combine_rows(examples, corrections, style)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--joint", type=Path, required=True)
    parser.add_argument("--tone", type=Path, required=True)
    parser.add_argument(
        "--run", action="append", required=True,
        help="NAME=JOINT_RUN_DIR,TONE_RUN_DIR; either directory may be empty.",
    )
    parser.add_argument(
        "--thresholds", type=float, nargs=3, metavar=("SPELLING", "GRAMMAR", "STYLE"),
        help="Override benchmark_style.THRESHOLDS for every run.",
    )
    args = parser.parse_args()
    if args.thresholds:
        benchmark_style.THRESHOLDS.update(zip(("spelling", "grammar", "style"), args.thresholds))

    rows = []
    for spec in args.run:
        name, dirs = spec.split("=", 1)
        joint_dir, tone_dir = (Path(part) if part else None for part in dirs.split(","))
        row = {"name": name}
        if joint_dir:
            examples, predictions = combined(args.joint, joint_dir)
            report = score_rows(examples, predictions)
            categories = report["categories"]
            row |= {
                "n": len(examples),
                "spelling": categories["spelling"]["f0_5"],
                "grammar": categories["grammar"]["f0_5"],
                "grammar_p": categories["grammar"]["precision"],
                "grammar_r": categories["grammar"]["recall"],
                "clean_fpr": report["clean_false_positive_rate"],
                "joint_stats": run_stats(joint_dir),
            }
        if tone_dir:
            examples, predictions = combined(args.tone, tone_dir)
            report = score_tone(examples, predictions)["all"]
            row |= {
                "tone_n": len(examples),
                "tone": report["f0_5"],
                "tone_p": report["precision"],
                "tone_r": report["recall"],
                "tone_fpr": report["false_positive_rate"],
                "tone_stats": run_stats(tone_dir),
            }
        rows.append(row)

    def cell(row, key, fmt):
        return format(row[key], fmt) if key in row else "-"

    print("| Model | Joint n | Spelling F0.5 | Grammar F0.5 (P / R) | Clean FPR | Tone n | Tone F0.5 (P / R) | Tone FPR |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for row in rows:
        grammar = (
            f"{row['grammar']:.3f} ({row['grammar_p']:.2f} / {row['grammar_r']:.2f})"
            if "grammar" in row else "-"
        )
        tone = (
            f"{row['tone']:.3f} ({row['tone_p']:.0%} / {row['tone_r']:.0%})"
            if "tone" in row else "-"
        )
        print(
            f"| {row['name']} | {cell(row, 'n', 'd')} | {cell(row, 'spelling', '.3f')} | {grammar} "
            f"| {cell(row, 'clean_fpr', '.1%')} | {cell(row, 'tone_n', 'd')} | {tone} "
            f"| {cell(row, 'tone_fpr', '.1%')} |"
        )
    for row in rows:
        print(row["name"], "joint", row.get("joint_stats"), "tone", row.get("tone_stats"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
