#!/usr/bin/env python3
"""Summarize accuracy, latency, disk size, and resident memory for a run."""

from __future__ import annotations

import argparse
import json
import math
from pathlib import Path
import subprocess
from typing import Any

try:
    from .benchmark_joint import combine_rows, score_rows
    from .benchmark_style import read_examples, read_jsonl
except ImportError:
    from benchmark_joint import combine_rows, score_rows
    from benchmark_style import read_examples, read_jsonl


def percentile(values: list[float], fraction: float) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    index = max(0, math.ceil(fraction * len(ordered)) - 1)
    return ordered[index]


def latency_summary(rows: list[dict[str, Any]]) -> dict[str, float | int | None]:
    values = [
        float(row["latency_ms"])
        for row in rows
        if isinstance(row.get("latency_ms"), (int, float))
    ]
    return {
        "samples": len(values),
        "p50_ms": percentile(values, 0.50),
        "p95_ms": percentile(values, 0.95),
        "max_ms": max(values) if values else None,
    }


def resident_memory_bytes(pid: int | None) -> int | None:
    if pid is None:
        return None
    result = subprocess.run(
        ["ps", "-o", "rss=", "-p", str(pid)],
        check=True,
        capture_output=True,
        text=True,
    )
    value = result.stdout.strip()
    return int(value) * 1024 if value else None


def build_report(
    examples_path: Path,
    run_dir: Path,
    model_path: Path | None,
    pid: int | None,
) -> dict[str, Any]:
    examples = read_examples(examples_path)
    corrections = read_jsonl(run_dir / "corrections.jsonl")
    style = read_jsonl(run_dir / "style.jsonl")
    ids = {str(row["id"]) for row in corrections} & {
        str(row["id"]) for row in style
    }
    selected = [example for example in examples if example.id in ids]
    combined = combine_rows(selected, corrections, style)
    accuracy = score_rows(selected, combined)
    correction_latency = latency_summary(corrections)
    style_latency = latency_summary(style)
    return {
        "examples": len(selected),
        "accuracy": accuracy,
        "latency": {
            "corrections": correction_latency,
            "style": style_latency,
            "first_model_feedback_p95_ms": correction_latency["p95_ms"],
            "sequential_full_p95_ms": (
                correction_latency["p95_ms"] + style_latency["p95_ms"]
                if correction_latency["p95_ms"] is not None
                and style_latency["p95_ms"] is not None
                else None
            ),
        },
        "resources": {
            "model_path": str(model_path) if model_path else None,
            "model_bytes": (
                model_path.stat().st_size
                if model_path and model_path.exists()
                else None
            ),
            "resident_bytes": resident_memory_bytes(pid),
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--pid", type=int)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    report = build_report(args.examples, args.run_dir, args.model, args.pid)
    rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
    print(rendered, end="")
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(rendered, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
