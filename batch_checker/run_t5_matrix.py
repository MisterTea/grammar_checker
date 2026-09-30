#!/usr/bin/env python3
"""Run a Hugging Face T5 checkpoint across the local GEC benchmark suite."""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys
import time


BENCHMARKS = ("conll14", "jfleg", "cweb-g", "cweb-s", "bea60k", "c4-500")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", required=True)
    parser.add_argument("--batch-size", type=int, default=32)
    parser.add_argument("--max-examples", type=int, default=5000)
    parser.add_argument("--root", type=Path, default=Path("datasets/benchmarks"))
    parser.add_argument(
        "--output-root", type=Path, default=Path("runs/benchmarks/t5-matrix")
    )
    args = parser.parse_args()

    if args.batch_size < 1:
        parser.error("--batch-size must be at least 1")
    if args.max_examples < 1:
        parser.error("--max-examples must be at least 1")

    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", args.model).strip("-")
    benchmark_script = Path(__file__).with_name("benchmark_gec.py")
    for benchmark in BENCHMARKS:
        source = args.root / benchmark / "source.txt"
        source_count = sum(1 for _ in source.open(encoding="utf-8"))
        limit = min(source_count, args.max_examples)
        output = args.output_root / slug / f"{benchmark}.txt"
        command = [
            sys.executable,
            str(benchmark_script),
            "--root",
            str(args.root),
            "run",
            benchmark,
            "--backend",
            "transformers-t5",
            "--model",
            args.model,
            "--batch-size",
            str(args.batch_size),
            "--max-tokens",
            "128",
            "--limit",
            str(limit),
            "--output",
            str(output),
            "--resume",
        ]
        while True:
            try:
                subprocess.run(command, check=True)
                break
            except (OSError, subprocess.CalledProcessError) as exc:
                print(
                    f"WARNING: {benchmark} failed: {exc}; retrying in 10 seconds.",
                    file=sys.stderr,
                    flush=True,
                )
                time.sleep(10)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
