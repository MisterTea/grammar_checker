#!/usr/bin/env python3
"""Run the four local MLX checkpoints on the structured style benchmark."""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import subprocess
import sys
import time
from urllib.error import URLError
from urllib.request import urlopen


MODELS = (
    ("gemma4-e4b", Path("models/mlx/e4b-it-mxfp4")),
    ("gemma4-e2b", Path("models/mlx/e2b-it-mxfp4")),
    ("grmr-v3-g4b", Path("models/mlx/grmr-v3-g4b-4bit")),
    ("grmr-v3-q4b", Path("models/mlx/grmr-v3-q4b-4bit")),
)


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
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument(
        "--models",
        nargs="+",
        choices=[slug for slug, _ in MODELS],
        default=[slug for slug, _ in MODELS],
    )
    parser.add_argument("--limit", type=int, default=0)
    parser.add_argument("--selection-offset", type=int, default=0)
    parser.add_argument("--system-prompt-file", type=Path)
    parser.add_argument("--input-format", choices=["json", "plain"], default="json")
    parser.add_argument(
        "--prefix-cache",
        action="store_true",
        help="Enable VLLM-MLX prefix caching (disabled by default for parity).",
    )
    parser.add_argument(
        "--output-root",
        type=Path,
        default=Path("runs/style-benchmarks/matrix-clean"),
    )
    args = parser.parse_args()
    if args.batch_size < 1:
        parser.error("--batch-size must be at least 1")
    executable = shutil.which("vllm-mlx")
    if not executable:
        raise RuntimeError("vllm-mlx is not installed; run `uv sync` first")

    host = f"http://127.0.0.1:{args.port}"
    benchmark_script = Path(__file__).with_name("benchmark_style.py")
    for slug, model_path in MODELS:
        if slug not in args.models:
            continue
        output = args.output_root / slug / "style-core.jsonl"
        report = args.output_root / slug / "style-core.report.json"
        while True:
            server: subprocess.Popen[bytes] | None = None
            try:
                print(f"Starting {slug} from {model_path}", flush=True)
                server_command = [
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
                        "512",
                        "--max-tokens",
                        "512",
                        "--max-request-tokens",
                        "2048",
                    ]
                if not args.prefix_cache:
                    server_command.append("--disable-prefix-cache")
                server = subprocess.Popen(server_command)
                wait_until_ready(host, server)
                command = [
                        sys.executable,
                        str(benchmark_script),
                        "run",
                        "style-core",
                        "--backend",
                        "openai",
                        "--host",
                        host,
                        "--model",
                        "benchmark",
                        "--batch-size",
                        str(args.batch_size),
                        "--max-tokens",
                        "256",
                        "--output",
                        str(output),
                        "--report",
                        str(report),
                        "--resume",
                        "--input-format",
                        args.input_format,
                    ]
                if args.limit:
                    command.extend(["--limit", str(args.limit)])
                if args.selection_offset:
                    command.extend(
                        ["--selection-offset", str(args.selection_offset)]
                    )
                if args.system_prompt_file:
                    command.extend(
                        ["--system-prompt-file", str(args.system_prompt_file)]
                    )
                subprocess.run(command, check=True)
                break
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
                    stop_server(server)
            time.sleep(10)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
