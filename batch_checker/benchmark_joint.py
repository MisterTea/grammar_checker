#!/usr/bin/env python3
"""Prepare, run, and score joint correction/style prompt-search examples."""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import asdict
import hashlib
import json
from pathlib import Path
import re
from typing import Any

try:
    from .benchmark_style import (
        StyleExample,
        apply_edits,
        f_score,
        parse_json_response,
        read_examples,
        read_jsonl,
        run_benchmark,
        two_call_edits,
        write_examples,
    )
except ImportError:
    from benchmark_style import (
        StyleExample,
        apply_edits,
        f_score,
        parse_json_response,
        read_examples,
        read_jsonl,
        run_benchmark,
        two_call_edits,
        write_examples,
    )


DEFAULT_ROOT = Path("datasets/joint-prompt-search")
SPLITS = ("search", "validation", "test")
CATEGORIES = ("spelling", "grammar", "style")
DISPLAY_CATEGORIES = (*CATEGORIES, "punctuation")


def stable_bucket(value: str, buckets: int = 10) -> int:
    digest = hashlib.sha256(value.encode("utf-8")).digest()
    return int.from_bytes(digest[:8], "big") % buckets


def strip_instruction(text: str) -> str:
    return re.sub(
        r"^(?:Fix|Improve|Remove)[^:]{0,80}:\s*",
        "",
        text.strip(),
        flags=re.IGNORECASE,
    )


def joint_example(
    example_id: str,
    dataset: str,
    source: str,
    reference: str,
    category: str,
    provenance: str,
) -> StyleExample:
    return StyleExample(
        id=example_id,
        dataset=dataset,
        source=source.strip(),
        references=[reference.strip()],
        expected_intent=category,
        should_suggest=category != "none",
        provenance=provenance,
    )


def add_pair(
    rows: dict[str, list[StyleExample]],
    split: str,
    base_id: str,
    dataset: str,
    source: str,
    reference: str,
    category: str,
    provenance: str,
) -> None:
    source = source.strip()
    reference = reference.strip()
    if not source or not reference or source == reference:
        return
    rows[split].append(
        joint_example(
            f"{base_id}-error",
            dataset,
            source,
            reference,
            category,
            provenance,
        )
    )
    rows[split].append(
        joint_example(
            f"{base_id}-clean",
            f"{dataset}-clean",
            reference,
            reference,
            "none",
            provenance,
        )
    )


def prepare(root: Path) -> None:
    rows: dict[str, list[StyleExample]] = {split: [] for split in SPLITS}

    style_path = Path("datasets/style-benchmarks/style-core/examples.jsonl")
    for example in read_examples(style_path):
        base_id = re.sub(r"-clean-\d+$", "", example.id)
        bucket = stable_bucket(f"style:{base_id}", 5)
        split = ("search", "search", "search", "validation", "test")[bucket]
        rows[split].append(
            StyleExample(
                **{
                    **asdict(example),
                    "expected_intent": (
                        "style" if example.should_suggest else "none"
                    ),
                }
            )
        )

    bea_source = Path("datasets/benchmarks/bea60k/source.txt").read_text(
        encoding="utf-8"
    ).splitlines()
    bea_reference = Path("datasets/benchmarks/bea60k/reference.txt").read_text(
        encoding="utf-8"
    ).splitlines()
    spelling_counts: Counter[str] = Counter()
    for index, (source, reference) in enumerate(
        zip(bea_source, bea_reference, strict=True)
    ):
        bucket = stable_bucket(f"bea:{source}\n{reference}", 5)
        split = ("search", "search", "search", "validation", "test")[bucket]
        if spelling_counts[split] >= 5000:
            continue
        source = source.strip()
        reference = reference.strip()
        if not source or not reference or source == reference:
            continue
        rows[split].append(
            joint_example(
                f"bea60k-{index}-error",
                "bea60k",
                source,
                reference,
                "spelling",
                "BEA-60K",
            )
        )
        spelling_counts[split] += 1

    for source_name in ("train", "validation"):
        path = Path(f"datasets/coedit/{source_name}.jsonl")
        grammar_counts: Counter[str] = Counter()
        for raw in read_jsonl(path):
            if raw.get("task") != "gec":
                continue
            source = strip_instruction(str(raw.get("src", "")))
            reference = str(raw.get("tgt", "")).strip()
            if source_name == "train":
                split = "search"
            else:
                split = (
                    "validation"
                    if stable_bucket(f"coedit:{raw.get('_id')}") < 5
                    else "test"
                )
            if grammar_counts[split] >= 5000:
                continue
            before = len(rows[split])
            add_pair(
                rows,
                split,
                f"coedit-{source_name}-{raw.get('_id')}",
                "coedit-gec",
                source,
                reference,
                "grammar",
                f"CoEdIT {source_name}",
            )
            if len(rows[split]) > before:
                grammar_counts[split] += 1

    for split, examples in rows.items():
        seen: set[tuple[str, str]] = set()
        unique = []
        for example in examples:
            key = (example.source, example.expected_intent)
            if key in seen:
                continue
            seen.add(key)
            unique.append(example)
        path = root / f"{split}.jsonl"
        write_examples(path, unique)
        counts = Counter(example.expected_intent for example in unique)
        print(f"{split}: {len(unique)} examples {dict(sorted(counts.items()))}")


def select_balanced(
    examples: list[StyleExample], per_class: int, offset: int
) -> list[StyleExample]:
    groups: dict[str, list[StyleExample]] = {
        category: [] for category in (*CATEGORIES, "none")
    }
    clean_by_origin: dict[str, list[StyleExample]] = {
        category: [] for category in ("grammar", "style")
    }
    for example in examples:
        if example.expected_intent != "none":
            groups[example.expected_intent].append(example)
            continue
        if example.dataset.startswith("coedit-gec"):
            clean_by_origin["grammar"].append(example)
        elif not example.dataset.startswith("bea60k"):
            clean_by_origin["style"].append(example)

    selected = []
    for category in CATEGORIES:
        selected.extend(groups[category][offset : offset + per_class])
    clean_origins = tuple(clean_by_origin)
    clean_each, remainder = divmod(per_class, len(clean_origins))
    for index, category in enumerate(clean_origins):
        count = clean_each + (index < remainder)
        start = offset // len(clean_origins)
        selected.extend(
            clean_by_origin[category][start : start + count]
        )
    return selected


def score_rows(
    examples: list[StyleExample], predictions: list[dict[str, Any]]
) -> dict[str, Any]:
    by_id = {example.id: example for example in examples}
    counts = {
        category: Counter(tp=0, fp=0, fn=0) for category in CATEGORIES
    }
    clean_total = clean_fp = malformed = exact = 0
    wrong_category = 0
    for prediction in predictions:
        example = by_id[str(prediction["id"])]
        predicted = {
            str(edit.get("category", ""))
            for edit in prediction.get("edits", [])
        } & set(DISPLAY_CATEGORIES)
        expected = example.expected_intent
        if prediction.get("error"):
            malformed += 1
        if expected == "none":
            clean_total += 1
            clean_fp += bool(predicted)
        for category in CATEGORIES:
            if category in predicted and expected == category:
                counts[category]["tp"] += 1
            elif category in predicted:
                counts[category]["fp"] += 1
            if expected == category and category not in predicted:
                counts[category]["fn"] += 1
        if expected in CATEGORIES and predicted and expected not in predicted:
            wrong_category += 1
        if (
            expected in CATEGORIES
            and str(prediction.get("revised", "")).strip()
            in {reference.strip() for reference in example.references}
        ):
            exact += 1

    category_reports = {}
    f_scores = []
    for category, counter in counts.items():
        precision = (
            counter["tp"] / (counter["tp"] + counter["fp"])
            if counter["tp"] + counter["fp"]
            else 0.0
        )
        recall = (
            counter["tp"] / (counter["tp"] + counter["fn"])
            if counter["tp"] + counter["fn"]
            else 0.0
        )
        score = f_score(precision, recall, beta=0.5)
        f_scores.append(score)
        category_reports[category] = {
            **counter,
            "precision": precision,
            "recall": recall,
            "f0_5": score,
        }
    clean_fpr = clean_fp / clean_total if clean_total else 0.0
    malformed_rate = malformed / len(predictions)
    macro = sum(f_scores) / len(f_scores)
    feasible = clean_fpr <= 0.05 and malformed_rate <= 0.01
    objective = macro if feasible else macro - 2 * max(0.0, clean_fpr - 0.05)
    return {
        "examples": len(predictions),
        "categories": category_reports,
        "macro_f0_5": macro,
        "clean_false_positive_rate": clean_fpr,
        "malformed_response_rate": malformed_rate,
        "wrong_category_rate": wrong_category / len(predictions),
        "reference_exact_match": exact / len(predictions),
        "feasible": feasible,
        "objective": objective,
    }


def combine_rows(
    examples: list[StyleExample],
    corrections: list[dict[str, Any]],
    style: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """Merges a corrections-prompt run and a style-prompt run as the apps do."""
    corrections_by_id = {str(row["id"]): row for row in corrections}
    style_by_id = {str(row["id"]): row for row in style}
    rows = []
    for example in examples:
        first, second = corrections_by_id[example.id], style_by_id[example.id]
        error = first.get("error") or second.get("error")
        unparseable = []
        responses = []
        for name, row in (("corrections", first), ("style", second)):
            try:
                responses.append(parse_json_response(row["raw"]))
            except (json.JSONDecodeError, ValueError):
                # Degenerate or empty output suggests nothing in the apps.
                unparseable.append(name)
                responses.append({"edits": []})
        edits = [] if error else two_call_edits(*responses, example.source)
        rows.append(
            {
                "id": example.id,
                "edits": [asdict(edit) for edit in edits],
                "revised": apply_edits(example.source, edits),
                "error": error,
                "unparseable": unparseable,
            }
        )
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("prepare")

    select_parser = subparsers.add_parser(
        "select", help="write a deterministic balanced subset"
    )
    select_parser.add_argument("split", choices=SPLITS)
    select_parser.add_argument("--per-class", type=int, default=25)
    select_parser.add_argument("--offset", type=int, default=0)
    select_parser.add_argument("--output", type=Path, required=True)

    run_parser = subparsers.add_parser("run")
    run_parser.add_argument("split", choices=SPLITS)
    run_parser.add_argument("--prompt-file", type=Path, required=True)
    run_parser.add_argument("--output", type=Path, required=True)
    run_parser.add_argument("--report", type=Path, required=True)
    run_parser.add_argument("--host", default="http://127.0.0.1:8001")
    run_parser.add_argument("--model", default="benchmark")
    run_parser.add_argument("--per-class", type=int, default=50)
    run_parser.add_argument("--offset", type=int, default=0)
    run_parser.add_argument("--batch-size", type=int, default=47)
    run_parser.add_argument("--resume", action="store_true")

    score_parser = subparsers.add_parser("score")
    score_parser.add_argument("split", choices=SPLITS)
    score_parser.add_argument("predictions", type=Path)
    score_parser.add_argument("--per-class", type=int, default=50)
    score_parser.add_argument("--offset", type=int, default=0)
    score_parser.add_argument("--report", type=Path)

    combine_parser = subparsers.add_parser(
        "combine", help="score a corrections run and a style run as two calls"
    )
    combine_parser.add_argument("split", choices=SPLITS)
    combine_parser.add_argument("corrections", type=Path)
    combine_parser.add_argument("style", type=Path)
    combine_parser.add_argument("--per-class", type=int, default=50)
    combine_parser.add_argument("--offset", type=int, default=0)
    combine_parser.add_argument("--report", type=Path)

    args = parser.parse_args()
    if args.command == "prepare":
        prepare(args.root)
        return 0
    split_path = args.root / f"{args.split}.jsonl"
    if not split_path.exists():
        prepare(args.root)
    selected = select_balanced(
        read_examples(split_path), args.per_class, args.offset
    )
    if args.command == "select":
        write_examples(args.output, selected)
        print(f"Wrote {len(selected)} examples to {args.output}")
        return 0
    if args.command == "run":
        output = Path(args.output)
        output.parent.mkdir(parents=True, exist_ok=True)
        with output.with_suffix(".examples.jsonl").open(
            "w", encoding="utf-8"
        ) as handle:
            for example in selected:
                handle.write(json.dumps(asdict(example), ensure_ascii=False) + "\n")
        examples_path = output.with_suffix(".examples.jsonl")
        run_benchmark(
            examples_path=examples_path,
            output=args.output,
            model=args.model,
            backend="openai",
            host=args.host,
            limit=0,
            max_tokens=384,
            resume=args.resume,
            batch_size=args.batch_size,
            system_prompt=args.prompt_file.read_text(encoding="utf-8").strip(),
            selection_offset=0,
            input_format="plain",
        )
        predictions = read_jsonl(args.output)
        report = score_rows(selected, predictions)
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0
    if args.command == "combine":
        predictions = combine_rows(
            selected, read_jsonl(args.corrections), read_jsonl(args.style)
        )
    else:
        predictions = read_jsonl(args.predictions)
    report = score_rows(selected, predictions)
    if args.command == "combine":
        report["unparseable_passes"] = sum(len(row["unparseable"]) for row in predictions)
    print(json.dumps(report, indent=2, sort_keys=True))
    if args.report:
        args.report.write_text(
            json.dumps(report, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
