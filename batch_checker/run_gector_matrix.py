#!/usr/bin/env python3
"""Run a persistent GECToR-compatible command over the GEC benchmarks.

The command must read one JSON object per stdin line and write one JSON object
per stdout line. Requests are ``{"id": N, "text": "..."}``; responses are
``{"id": N, "corrected": "...", "latency_ms": 12.3}``. This keeps the
benchmark independent of a particular PyTorch, ONNX, or Core ML GECToR port.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import shlex
import subprocess
import time

from benchmark_gec import read_lines, valid_generation, write_lines


BENCHMARKS = ("conll14", "jfleg", "cweb-g", "cweb-s", "bea60k", "c4-500")


def run_command(
    command: str,
    sources: list[str],
    timeout: float,
) -> tuple[list[str], list[float]]:
    process = subprocess.Popen(
        shlex.split(command),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=None,
        text=True,
        encoding="utf-8",
        bufsize=1,
    )
    assert process.stdin is not None
    assert process.stdout is not None
    predictions: list[str] = []
    latencies: list[float] = []
    try:
        for index, source in enumerate(sources):
            started = time.perf_counter()
            process.stdin.write(
                json.dumps({"id": index, "text": source}, ensure_ascii=False)
                + "\n"
            )
            process.stdin.flush()
            # A persistent process avoids counting model load for every row.
            line = process.stdout.readline()
            if not line:
                raise RuntimeError(
                    f"GECToR command exited early with {process.poll()}"
                )
            response = json.loads(line)
            if response.get("id") != index:
                raise ValueError(
                    f"Response ID {response.get('id')} != request {index}"
                )
            corrected = str(response.get("corrected", "")).strip()
            if not valid_generation(source, corrected):
                raise ValueError(f"Invalid correction at row {index + 1}")
            predictions.append(corrected)
            latencies.append(
                float(
                    response.get(
                        "latency_ms",
                        (time.perf_counter() - started) * 1000,
                    )
                )
            )
    finally:
        if process.stdin:
            process.stdin.close()
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=10)
    if process.returncode:
        raise subprocess.CalledProcessError(process.returncode, command)
    return predictions, latencies


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", required=True)
    parser.add_argument("--root", type=Path, default=Path("datasets/benchmarks"))
    parser.add_argument(
        "--output-root", type=Path, default=Path("runs/benchmarks/gector-matrix")
    )
    parser.add_argument("--max-examples", type=int, default=5000)
    parser.add_argument("--shutdown-timeout", type=float, default=30)
    args = parser.parse_args()
    if args.max_examples < 1:
        parser.error("--max-examples must be positive")

    args.output_root.mkdir(parents=True, exist_ok=True)
    for benchmark in BENCHMARKS:
        sources = read_lines(args.root / benchmark / "source.txt")
        sources = sources[: args.max_examples]
        predictions, latencies = run_command(
            args.command, sources, args.shutdown_timeout
        )
        output = args.output_root / f"{benchmark}.txt"
        write_lines(output, predictions)
        (args.output_root / f"{benchmark}.latency.json").write_text(
            json.dumps(
                {
                    "examples": len(latencies),
                    "latency_ms": latencies,
                }
            )
            + "\n",
            encoding="utf-8",
        )
        print(f"{benchmark}: {len(predictions)} predictions -> {output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
