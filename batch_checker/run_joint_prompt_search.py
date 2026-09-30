#!/usr/bin/env python3
"""Run successive-halving prompt search for Gemma 4 E4B."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import time
from typing import Any

try:
    from .joint_prompt_candidates import CANDIDATES
    from .run_style_matrix import stop_server, wait_until_ready
except ImportError:
    from joint_prompt_candidates import CANDIDATES
    from run_style_matrix import stop_server, wait_until_ready


MODEL = Path("models/mlx/e4b-it-mxfp4")


def start_server(
    executable: str, port: int, batch_size: int, prefix_cache: bool
) -> subprocess.Popen[bytes]:
    command = [
        executable,
        "serve",
        str(MODEL),
        "--served-model-name",
        "benchmark",
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--continuous-batching",
        "--use-paged-cache",
        "--max-num-seqs",
        str(batch_size),
        "--prefill-batch-size",
        str(batch_size),
        "--completion-batch-size",
        str(batch_size),
        "--cache-memory-mb",
        "512",
        "--max-tokens",
        "512",
        "--max-request-tokens",
        "2048",
    ]
    if not prefix_cache:
        command.append("--disable-prefix-cache")
    server = subprocess.Popen(command)
    wait_until_ready(f"http://127.0.0.1:{port}", server)
    return server


def ranking_key(report: dict[str, Any]) -> tuple[bool, float, float]:
    return (
        bool(report["feasible"]),
        float(report["objective"]),
        -float(report["clean_false_positive_rate"]),
    )


def run_candidate(
    *,
    script: Path,
    root: Path,
    host: str,
    name: str,
    prompt: Path,
    split: str,
    stage: str,
    per_class: int,
    offset: int,
    batch_size: int,
) -> dict[str, Any]:
    stage_root = root / stage / name
    output = stage_root / "predictions.jsonl"
    report = stage_root / "report.json"
    if report.exists():
        existing = json.loads(report.read_text(encoding="utf-8"))
        if float(existing.get("malformed_response_rate", 1.0)) == 0:
            print(f"Reusing completed {stage}/{name}", flush=True)
            return existing
    command = [
        sys.executable,
        str(script),
        "run",
        split,
        "--prompt-file",
        str(prompt),
        "--output",
        str(output),
        "--report",
        str(report),
        "--host",
        host,
        "--per-class",
        str(per_class),
        "--offset",
        str(offset),
        "--batch-size",
        str(batch_size),
        "--resume",
    ]
    while True:
        try:
            subprocess.run(command, check=True)
            result = json.loads(report.read_text(encoding="utf-8"))
            if float(result["malformed_response_rate"]) == 0:
                return result
            raise RuntimeError(
                f"{name} has malformed responses; remove {output} to retry"
            )
        except (OSError, RuntimeError, subprocess.CalledProcessError) as exc:
            print(f"WARNING: {stage}/{name} failed: {exc}", file=sys.stderr)
            # Resume handles transport interruption. A malformed completed row
            # cannot be resumed safely, so regenerate this candidate.
            if report.exists():
                report.unlink()
            if output.exists():
                output.unlink()
            examples = output.with_suffix(".examples.jsonl")
            if examples.exists():
                examples.unlink()
            time.sleep(10)


def write_summary(
    root: Path, stages: dict[str, dict[str, dict[str, Any]]], winner: str
) -> None:
    summary = {"winner": winner, "stages": stages}
    (root / "summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-root", type=Path, default=Path("runs/joint-search"))
    parser.add_argument("--port", type=int, default=8001)
    parser.add_argument("--batch-size", type=int, default=47)
    parser.add_argument("--stage1-per-class", type=int, default=50)
    parser.add_argument("--stage2-per-class", type=int, default=150)
    parser.add_argument("--validation-per-class", type=int, default=200)
    parser.add_argument("--test-per-class", type=int, default=250)
    args = parser.parse_args()

    executable = shutil.which("vllm-mlx")
    if not executable:
        raise RuntimeError("vllm-mlx is not installed; run `uv sync` first")
    if not MODEL.exists():
        raise FileNotFoundError(MODEL)

    script = Path(__file__).with_name("benchmark_joint.py")
    prompt_root = args.output_root / "prompts"
    prompt_root.mkdir(parents=True, exist_ok=True)
    prompts: dict[str, Path] = {}
    for name, text in CANDIDATES.items():
        prompts[name] = prompt_root / f"{name}.txt"
        prompts[name].write_text(text.strip() + "\n", encoding="utf-8")

    host = f"http://127.0.0.1:{args.port}"
    stages: dict[str, dict[str, dict[str, Any]]] = {}
    server: subprocess.Popen[bytes] | None = None
    try:
        server = start_server(executable, args.port, args.batch_size, True)

        stages["stage1_search"] = {
            name: run_candidate(
                script=script,
                root=args.output_root,
                host=host,
                name=name,
                prompt=prompt,
                split="search",
                stage="stage1-search",
                per_class=args.stage1_per_class,
                offset=0,
                batch_size=args.batch_size,
            )
            for name, prompt in prompts.items()
        }
        promoted = sorted(
            prompts,
            key=lambda name: ranking_key(stages["stage1_search"][name]),
            reverse=True,
        )[:3]

        stages["stage2_search"] = {
            name: run_candidate(
                script=script,
                root=args.output_root,
                host=host,
                name=name,
                prompt=prompts[name],
                split="search",
                stage="stage2-search",
                per_class=args.stage2_per_class,
                offset=args.stage1_per_class,
                batch_size=args.batch_size,
            )
            for name in promoted
        }
        finalists = sorted(
            promoted,
            key=lambda name: ranking_key(stages["stage2_search"][name]),
            reverse=True,
        )[:2]

        stages["validation"] = {
            name: run_candidate(
                script=script,
                root=args.output_root,
                host=host,
                name=name,
                prompt=prompts[name],
                split="validation",
                stage="validation",
                per_class=args.validation_per_class,
                offset=0,
                batch_size=args.batch_size,
            )
            for name in finalists
        }
        winner = max(
            finalists,
            key=lambda name: ranking_key(stages["validation"][name]),
        )

        # Final test is uncached so the reported winner does not depend on the
        # search-time prefix-cache optimization.
        stop_server(server)
        server = start_server(executable, args.port, args.batch_size, False)
        stages["test"] = {
            winner: run_candidate(
                script=script,
                root=args.output_root,
                host=host,
                name=winner,
                prompt=prompts[winner],
                split="test",
                stage="test-uncached",
                per_class=args.test_per_class,
                offset=0,
                batch_size=args.batch_size,
            )
        }
        write_summary(args.output_root, stages, winner)
        print(f"Winner: {winner}")
        return 0
    finally:
        if server is not None:
            stop_server(server)


if __name__ == "__main__":
    raise SystemExit(main())
