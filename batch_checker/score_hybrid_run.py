#!/usr/bin/env python3
"""Score separate grammar, punctuation, spelling, and style pass files."""

from __future__ import annotations

import argparse
from dataclasses import asdict
import json
from pathlib import Path
from typing import Any

from benchmark_joint import score_rows
from benchmark_style import (
    accepted_edits,
    apply_edits,
    parse_json_response,
    read_examples,
    read_jsonl,
)
from report_hybrid_baseline import latency_summary


PASS_CATEGORIES = {
    "grammar": frozenset({"grammar"}),
    "punctuation": frozenset({"punctuation"}),
    "spelling": frozenset({"spelling"}),
    "style": frozenset({"style"}),
}


def score(
    examples_path: Path,
    run_dir: Path,
    pass_names: tuple[str, ...] = tuple(PASS_CATEGORIES),
) -> dict[str, Any]:
    pass_rows = {
        name: {
            str(row["id"]): row
            for row in read_jsonl(run_dir / f"{name}.jsonl")
        }
        for name in pass_names
        if (run_dir / f"{name}.jsonl").exists()
    }
    if not pass_rows:
        raise ValueError(f"No pass files found in {run_dir}")
    common_ids = set.intersection(
        *({*rows} for rows in pass_rows.values())
    )
    examples = [
        example
        for example in read_examples(examples_path)
        if example.id in common_ids
    ]
    predictions = []
    malformed = {name: 0 for name in pass_rows}
    for example in examples:
        accepted = []
        errors = []
        for name, rows in pass_rows.items():
            row = rows[example.id]
            if row.get("error"):
                errors.append(f"{name}: {row['error']}")
                continue
            try:
                response = parse_json_response(str(row.get("raw", "")))
            except (json.JSONDecodeError, ValueError) as error:
                malformed[name] += 1
                errors.append(f"{name}: {error}")
                continue
            accepted = accepted_edits(
                response,
                example.source,
                PASS_CATEGORIES[name],
                accepted,
            )
        predictions.append(
            {
                "id": example.id,
                "edits": [asdict(edit) for edit in accepted],
                "revised": apply_edits(example.source, accepted),
                "error": "; ".join(errors) or None,
            }
        )

    return {
        "accuracy": score_rows(examples, predictions),
        "latency": {
            name: latency_summary(list(rows.values()))
            for name, rows in pass_rows.items()
        },
        "malformed_by_pass": malformed,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument(
        "--passes",
        nargs="+",
        choices=PASS_CATEGORIES,
        default=list(PASS_CATEGORIES),
    )
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    report = score(args.examples, args.run_dir, tuple(args.passes))
    rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
    print(rendered, end="")
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(rendered, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
