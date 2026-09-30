#!/usr/bin/env python3
"""Score one joint prompt on a split, restarting the server after failures."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

try:
    from .benchmark_style import read_jsonl
    from .run_joint_prompt_search import start_server
    from .run_style_matrix import stop_server, wait_until_ready
except ImportError:
    from benchmark_style import read_jsonl
    from run_joint_prompt_search import start_server
    from run_style_matrix import stop_server, wait_until_ready


ROOT = Path(__file__).resolve().parents[1]
LLAMA_SERVER = ROOT / "macos/Resources/Tools/llama-server"
LLAMA_MODEL = (
    Path.home()
    / "Library/Application Support/GrammarChecker/gemma-4-E4B-it-Q4_K_M.gguf"
)


def start_llama_server(
    port: int, parallel: int, log_path: Path
) -> subprocess.Popen[bytes]:
    """Serve the macOS app's GGUF model with the app's llama.cpp build."""
    if not LLAMA_SERVER.exists():
        raise RuntimeError("Run macos/scripts/bootstrap_llama.sh first")
    if not LLAMA_MODEL.exists():
        raise RuntimeError(f"Missing {LLAMA_MODEL}; download it in the macOS app")
    return subprocess.Popen(
        [
            str(LLAMA_SERVER),
            "--model",
            str(LLAMA_MODEL),
            "--host",
            "127.0.0.1",
            "--port",
            str(port),
            "--jinja",
            "--parallel",
            str(parallel),
            "--ctx-size",
            str(2048 * parallel),
        ],
        stdout=log_path.open("ab"),
        stderr=subprocess.STDOUT,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prompt_file", type=Path)
    parser.add_argument("--split", default="validation")
    parser.add_argument("--per-class", type=int, default=200)
    parser.add_argument("--output-root", type=Path, required=True)
    parser.add_argument("--batch-size", type=int, default=47)
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument(
        "--runtime",
        choices=("llama", "vllm-mlx"),
        default="llama",
        help=(
            "llama serves the shipped GGUF model; the MLX Gemma 4 E4B "
            "checkpoints often emit malformed JSON keys such as '\"\"source'"
        ),
    )
    args = parser.parse_args()
    with socket.socket() as probe:
        if probe.connect_ex(("127.0.0.1", args.port)) == 0:
            parser.error(f"port {args.port} is already in use by another run")
    executable = shutil.which("vllm-mlx")
    if args.runtime == "vllm-mlx" and not executable:
        raise RuntimeError("vllm-mlx is not installed; run `uv sync` first")

    args.output_root.mkdir(parents=True, exist_ok=True)
    predictions = args.output_root / "predictions.jsonl"
    report = args.output_root / "report.json"
    host = f"http://127.0.0.1:{args.port}"
    command = [
        sys.executable,
        str(Path(__file__).with_name("benchmark_joint.py")),
        "run",
        args.split,
        "--prompt-file",
        str(args.prompt_file),
        "--output",
        str(predictions),
        "--report",
        str(report),
        "--host",
        host,
        "--per-class",
        str(args.per_class),
        "--batch-size",
        str(args.batch_size),
        "--resume",
    ]
    while True:
        server: subprocess.Popen[bytes] | None = None
        try:
            if args.runtime == "llama":
                server = start_llama_server(
                    args.port, args.batch_size, args.output_root / "server.log"
                )
            else:
                server = start_server(executable, args.port, args.batch_size, False)
            wait_until_ready(host, server)
            subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
            break
        except (OSError, RuntimeError, TimeoutError, subprocess.CalledProcessError) as exc:
            print(f"WARNING: run interrupted: {exc}; retrying", flush=True)
        finally:
            if server is not None:
                stop_server(server)
        time.sleep(10)

    rows = read_jsonl(predictions)
    mean_chars = sum(len(row.get("raw", "")) for row in rows) / max(1, len(rows))
    summary = json.loads(report.read_text(encoding="utf-8"))
    summary["mean_response_chars"] = mean_chars
    report.write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
