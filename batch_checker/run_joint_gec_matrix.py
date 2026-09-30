#!/usr/bin/env python3
"""Run the production Gemma E4B structured prompt on standard GEC benchmarks."""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import time

try:
    from .benchmark_gec import read_lines, valid_generation
    from .run_style_matrix import stop_server, wait_until_ready
except ImportError:
    from benchmark_gec import read_lines, valid_generation
    from run_style_matrix import stop_server, wait_until_ready


MODEL = Path("models/mlx/e4b-it-mxfp4")
BENCHMARKS = ("conll14", "jfleg", "cweb-g", "cweb-s", "bea60k")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--batch-size", type=int, default=47)
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument("--max-examples", type=int, default=5000)
    parser.add_argument(
        "--output-root",
        type=Path,
        default=Path("runs/benchmarks/joint-e4b-production"),
    )
    args = parser.parse_args()
    executable = shutil.which("vllm-mlx")
    if not executable:
        raise RuntimeError("vllm-mlx is not installed; run `uv sync` first")
    if not MODEL.exists():
        raise FileNotFoundError(MODEL)

    script = Path(__file__).with_name("benchmark_gec.py")
    jobs = []
    for benchmark in BENCHMARKS:
        source = Path(f"datasets/benchmarks/{benchmark}/source.txt")
        count = len(read_lines(source))
        limit = min(count, args.max_examples)
        output = args.output_root / f"{benchmark}.txt"
        completed = read_lines(output) if output.exists() else []
        if len(completed) == limit and all(
            valid_generation(source_text, prediction)
            for source_text, prediction in zip(
                read_lines(source)[:limit], completed
            )
        ):
            continue
        jobs.append((benchmark, limit, output))

    host = f"http://127.0.0.1:{args.port}"
    while jobs:
        server: subprocess.Popen[bytes] | None = None
        try:
            server = subprocess.Popen(
                [
                    executable,
                    "serve",
                    str(MODEL),
                    "--served-model-name",
                    "benchmark",
                    "--host",
                    "127.0.0.1",
                    "--port",
                    str(args.port),
                    "--continuous-batching",
                    "--use-paged-cache",
                    "--max-num-seqs",
                    str(args.batch_size),
                    "--prefill-batch-size",
                    str(args.batch_size),
                    "--completion-batch-size",
                    str(args.batch_size),
                    "--cache-memory-mb",
                    "512",
                    "--max-tokens",
                    "512",
                    "--max-request-tokens",
                    "2048",
                    "--disable-prefix-cache",
                ]
            )
            wait_until_ready(host, server)
            while jobs:
                benchmark, limit, output = jobs[0]
                command = [
                    sys.executable,
                    str(script),
                    "run",
                    benchmark,
                    "--backend",
                    "vllm-mlx",
                    "--vllm-host",
                    host,
                    "--model",
                    "benchmark",
                    "--profile",
                    "structured",
                    "--batch-size",
                    str(args.batch_size),
                    "--max-tokens",
                    "384",
                    "--limit",
                    str(limit),
                    "--output",
                    str(output),
                    "--resume",
                ]
                subprocess.run(command, check=True)
                score = subprocess.run(
                    [
                        sys.executable,
                        str(script),
                        "score",
                        benchmark,
                        str(output),
                    ],
                    check=True,
                    text=True,
                    capture_output=True,
                )
                report = output.with_suffix(".score.txt")
                report.write_text(score.stdout + score.stderr, encoding="utf-8")
                print(score.stdout, end="", flush=True)
                jobs.pop(0)
        except (
            OSError,
            RuntimeError,
            TimeoutError,
            subprocess.CalledProcessError,
        ) as exc:
            print(f"WARNING: benchmark interrupted: {exc}; retrying", flush=True)
        finally:
            if server is not None:
                stop_server(server)
        if jobs:
            time.sleep(10)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
