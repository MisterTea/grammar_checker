#!/usr/bin/env python3
"""Run the four-model GEC matrix with exactly one VLLM-MLX server at a time."""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import time
from urllib.error import URLError
from urllib.request import urlopen

from benchmark_gec import read_lines, valid_generation


MODELS = (
    ("gemma4-e4b", Path("models/mlx/e4b-it-mxfp4"), "gemma"),
    ("gemma4-e2b", Path("models/mlx/e2b-it-mxfp4"), "gemma"),
    ("grmr-v3-g4b", Path("models/mlx/grmr-v3-g4b-4bit"), "grmr-g"),
    ("grmr-v3-q4b", Path("models/mlx/grmr-v3-q4b-4bit"), "grmr-q"),
)
BENCHMARKS = ("conll14", "jfleg", "cweb-g", "cweb-s", "bea60k", "c4-500")


def cap_output(path: Path, limit: int) -> None:
    if not path.exists():
        return
    lines = path.read_text(encoding="utf-8").splitlines()
    if len(lines) <= limit:
        return
    path.write_text(
        "".join(f"{line}\n" for line in lines[:limit]),
        encoding="utf-8",
    )
    print(f"Trimmed {path} from {len(lines)} to {limit} examples", flush=True)


def wait_until_ready(host: str, server: subprocess.Popen[bytes]) -> None:
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        if server.poll() is not None:
            raise RuntimeError(f"VLLM-MLX exited with status {server.returncode}")
        try:
            with urlopen(f"{host}/v1/models", timeout=2):
                return
        except (URLError, TimeoutError):
            time.sleep(0.5)
    raise TimeoutError("VLLM-MLX did not become ready within 120 seconds")


def stop_server(server: subprocess.Popen[bytes]) -> None:
    if server.poll() is not None:
        return
    server.terminate()
    try:
        server.wait(timeout=30)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--batch-size", type=int, default=47)
    parser.add_argument("--root", type=Path, default=Path("datasets/benchmarks"))
    parser.add_argument(
        "--output-root", type=Path, default=Path("runs/benchmarks/vllm-matrix")
    )
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument(
        "--max-examples",
        type=int,
        default=5000,
        help="Cap benchmarks larger than this many examples (default: 5000).",
    )
    parser.add_argument(
        "--resume",
        action="store_true",
        help="Accepted for compatibility; matrix runs always resume safely.",
    )
    args = parser.parse_args()

    if args.batch_size < 1:
        parser.error("--batch-size must be at least 1")
    if args.max_examples < 1:
        parser.error("--max-examples must be at least 1")
    executable = shutil.which("vllm-mlx")
    if not executable:
        raise RuntimeError("vllm-mlx is not installed; run `uv sync` first")

    host = f"http://127.0.0.1:{args.port}"
    benchmark_script = Path(__file__).with_name("benchmark_gec.py")
    for slug, model_path, profile in MODELS:
        if not model_path.exists():
            raise FileNotFoundError(model_path)
        jobs: list[tuple[str, int, Path]] = []
        for benchmark in BENCHMARKS:
            source = args.root / benchmark / "source.txt"
            source_count = sum(1 for _ in source.open(encoding="utf-8"))
            limit = args.max_examples if source_count > args.max_examples else 0
            expected = limit or source_count
            output = args.output_root / slug / f"{benchmark}.txt"
            if limit:
                cap_output(output, limit)
            completed = (
                sum(1 for _ in output.open(encoding="utf-8"))
                if output.exists()
                else 0
            )
            if completed == expected:
                sources = read_lines(source)[:expected]
                predictions = read_lines(output)
                if all(
                    valid_generation(source_text, prediction)
                    for source_text, prediction in zip(sources, predictions)
                ):
                    print(f"Skipping completed {slug}/{benchmark}", flush=True)
                    continue
                print(
                    f"Repairing invalid output in {slug}/{benchmark}",
                    flush=True,
                )
            if completed > expected:
                raise ValueError(f"{output} has {completed} lines; expected {expected}")
            jobs.append((benchmark, limit, output))
        if not jobs:
            print(f"Skipping completed model {slug}", flush=True)
            continue

        while jobs:
            server: subprocess.Popen[bytes] | None = None
            try:
                print(f"Starting {slug} from {model_path}", flush=True)
                server = subprocess.Popen(
                    [
                        executable,
                        "serve",
                        str(model_path),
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
                        "256",
                        "--max-tokens",
                        "128",
                        "--max-request-tokens",
                        "128",
                        "--disable-prefix-cache",
                    ]
                )
                wait_until_ready(host, server)
                while jobs:
                    benchmark, limit, output = jobs[0]
                    command = [
                        sys.executable,
                        str(benchmark_script),
                        "--root",
                        str(args.root),
                        "run",
                        benchmark,
                        "--backend",
                        "vllm-mlx",
                        "--vllm-host",
                        host,
                        "--model",
                        "benchmark",
                        "--profile",
                        profile,
                        "--batch-size",
                        str(args.batch_size),
                        "--max-tokens",
                        "128",
                        "--output",
                        str(output),
                    ]
                    if limit:
                        command.extend(["--limit", str(limit)])
                    command.append("--resume")
                    subprocess.run(command, check=True)
                    jobs.pop(0)
            except (
                OSError,
                RuntimeError,
                TimeoutError,
                subprocess.CalledProcessError,
            ) as exc:
                print(
                    f"WARNING: {slug} failed: {exc}; retrying in 10 seconds.",
                    file=sys.stderr,
                    flush=True,
                )
            finally:
                if server is not None:
                    print(f"Stopping {slug}", flush=True)
                    stop_server(server)
            if jobs:
                time.sleep(10)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
