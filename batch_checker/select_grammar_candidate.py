#!/usr/bin/env python3
"""Select the most accurate locally measured grammar candidate within gates."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any


def select_candidate(
    candidates: list[dict[str, Any]],
    max_p95_ms: float,
    max_false_positive_rate: float,
    max_model_bytes: int,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    evaluated = []
    for candidate in candidates:
        reasons = []
        if not candidate.get("local_measurement", False):
            reasons.append("not measured on the target Mac")
        if candidate.get("p95_ms") is None:
            reasons.append("missing p95 latency")
        elif float(candidate["p95_ms"]) > max_p95_ms:
            reasons.append("latency gate")
        if candidate.get("clean_false_positive_rate") is None:
            reasons.append("missing clean false-positive rate")
        elif (
            float(candidate["clean_false_positive_rate"])
            > max_false_positive_rate
        ):
            reasons.append("false-positive gate")
        if candidate.get("model_bytes") is None:
            reasons.append("missing model size")
        elif int(candidate["model_bytes"]) > max_model_bytes:
            reasons.append("model-size gate")
        evaluated.append({**candidate, "eligible": not reasons, "reasons": reasons})

    eligible = [candidate for candidate in evaluated if candidate["eligible"]]
    if not eligible:
        raise ValueError("No candidate satisfies every release gate")
    selected = max(
        eligible,
        key=lambda candidate: (
            float(candidate.get("grammar_f0_5", 0)),
            -float(candidate["p95_ms"]),
        ),
    )
    return selected, evaluated


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("candidates", type=Path)
    parser.add_argument("--max-p95-ms", type=float, default=3000)
    parser.add_argument("--max-fpr", type=float, default=0.05)
    parser.add_argument("--max-model-gb", type=float, default=5)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    candidates = json.loads(args.candidates.read_text(encoding="utf-8"))
    selected, evaluated = select_candidate(
        candidates,
        args.max_p95_ms,
        args.max_fpr,
        int(args.max_model_gb * 1_000_000_000),
    )
    report = {"selected": selected["name"], "candidates": evaluated}
    rendered = json.dumps(report, indent=2, sort_keys=True) + "\n"
    print(rendered, end="")
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(rendered, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
