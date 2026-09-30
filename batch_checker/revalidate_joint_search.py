#!/usr/bin/env python3
"""Complete corrected-control validation using saved prompt-search predictions."""

from __future__ import annotations

import json
from pathlib import Path
import shutil
import subprocess
import time

try:
    from .benchmark_joint import read_examples, score_rows, select_balanced
    from .benchmark_style import read_jsonl, run_benchmark, write_examples, write_jsonl
    from .run_joint_prompt_search import MODEL, ranking_key, start_server
    from .run_style_matrix import stop_server
except ImportError:
    from benchmark_joint import read_examples, score_rows, select_balanced
    from benchmark_style import read_jsonl, run_benchmark, write_examples, write_jsonl
    from run_joint_prompt_search import MODEL, ranking_key, start_server
    from run_style_matrix import stop_server


ROOT = Path("runs/joint-search")
OUTPUT_ROOT = ROOT / "corrected-controls"
PROMPTS = ROOT / "prompts"
BATCH_SIZE = 47
PORT = 8001


def selected(split: str, per_class: int):
    return select_balanced(
        read_examples(Path(f"datasets/joint-prompt-search/{split}.jsonl")),
        per_class,
        0,
    )


def complete_predictions(
    name: str,
    split: str,
    per_class: int,
    existing_paths: list[Path],
    server: subprocess.Popen[bytes],
) -> tuple[dict, subprocess.Popen[bytes]]:
    examples = selected(split, per_class)
    wanted = {example.id for example in examples}
    predictions = {}
    for path in existing_paths:
        if path.exists():
            predictions.update(
                (str(row["id"]), row)
                for row in read_jsonl(path)
                if str(row["id"]) in wanted
            )

    destination = OUTPUT_ROOT / split / name
    destination.mkdir(parents=True, exist_ok=True)
    missing = [example for example in examples if example.id not in predictions]
    if missing:
        missing_examples = destination / "missing.examples.jsonl"
        missing_predictions = destination / "missing.predictions.jsonl"
        write_examples(missing_examples, missing)
        while True:
            try:
                run_benchmark(
                    examples_path=missing_examples,
                    output=missing_predictions,
                    model="benchmark",
                    backend="openai",
                    host=f"http://127.0.0.1:{PORT}",
                    limit=0,
                    max_tokens=384,
                    resume=True,
                    batch_size=BATCH_SIZE,
                    system_prompt=(PROMPTS / f"{name}.txt").read_text(
                        encoding="utf-8"
                    ).strip(),
                    selection_offset=0,
                    input_format="plain",
                )
                break
            except (OSError, RuntimeError) as exc:
                print(f"WARNING: {split}/{name} interrupted: {exc}", flush=True)
                stop_server(server)
                time.sleep(10)
                server = start_server(
                    shutil.which("vllm-mlx") or "vllm-mlx",
                    PORT,
                    BATCH_SIZE,
                    split != "test",
                )
        predictions.update(
            (str(row["id"]), row) for row in read_jsonl(missing_predictions)
        )

    ordered = [predictions[example.id] for example in examples]
    write_jsonl(destination / "predictions.jsonl", ordered)
    report = score_rows(examples, ordered)
    (destination / "report.json").write_text(
        json.dumps(report, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return report, server


def main() -> int:
    executable = shutil.which("vllm-mlx")
    if not executable:
        raise RuntimeError("vllm-mlx is not installed")
    if not MODEL.exists():
        raise FileNotFoundError(MODEL)

    server = start_server(executable, PORT, BATCH_SIZE, True)
    try:
        validation = {}
        validation["minimal"], server = complete_predictions(
            "minimal",
            "validation",
            200,
            [ROOT / "validation/minimal/predictions.jsonl"],
            server,
        )
        validation["hierarchy"], server = complete_predictions(
            "hierarchy", "validation", 200, [], server
        )
        winner = max(validation, key=lambda name: ranking_key(validation[name]))

        stop_server(server)
        server = start_server(executable, PORT, BATCH_SIZE, False)
        existing = (
            [ROOT / "test-uncached/minimal/predictions.jsonl"]
            if winner == "minimal"
            else []
        )
        test, server = complete_predictions(
            winner, "test", 250, existing, server
        )
        summary = {"winner": winner, "validation": validation, "test": test}
        (OUTPUT_ROOT / "summary.json").write_text(
            json.dumps(summary, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    finally:
        stop_server(server)


if __name__ == "__main__":
    raise SystemExit(main())
