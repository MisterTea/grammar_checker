#!/usr/bin/env python3
"""Evaluate grammar correction using LanguageTool as judge."""

from __future__ import annotations

import argparse
import csv
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import os
import shutil
import time
from typing import Callable
from urllib import error as urllib_error
from urllib import request as urllib_request

import language_tool_python
import torch
from dotenv import load_dotenv
from sqlitedict import SqliteDict
from transformers import (
    AutoModelForCausalLM,
    AutoProcessor,
    AutoTokenizer,
    Gemma3nForConditionalGeneration,
    T5ForConditionalGeneration,
)


SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes to the text to correct any grammar and spelling errors.
The text may be incomplete, so please refrain from making any changes beyond the end of the text.
Do not put a period at the end of the corrected text."""

PROMPT_FOOTER = "\n\nCorrected text:"
T5_PREFIX = "Fix grammatical errors in this sentence: "
QWEN3_THINK_END_TOKEN_ID = 151668
OPENAI_JUDGE_CACHE_VERSION = "v1"
OPENAI_JUDGE_SYSTEM_PROMPT = """You are a strict evaluator for grammar correction.
Decide whether the candidate text is an acceptable correction of the original text.

Return JSON with:
- verdict: one of "pass", "fail", or "skip"
- reason: a short snake_case reason

Return JSON only. Do not include markdown, analysis, or extra keys.

Use "pass" when the candidate is grammatically acceptable, preserves the original meaning, and does not introduce new errors.
Use "fail" when the candidate is empty, leaves clear grammar/spelling errors, introduces clear errors, or changes meaning unnecessarily.
Use "skip" only when the original text is too ambiguous or incomplete for a reliable judgment."""


@dataclass
class JudgeResult:
    verdict: str
    reason: str
    cached: bool = False


def select_device():
    if torch.backends.mps.is_available():
        return "mps", torch.float16
    if torch.cuda.is_available():
        return "cuda", torch.bfloat16
    return "cpu", torch.float32


def is_smollm3(tokenizer) -> bool:
    name = getattr(tokenizer, "name_or_path", "") or ""
    return any(tag in name for tag in ("SmolLM3", "SmolLM2", "SmolLM"))


def is_qwen3(tokenizer_or_name) -> bool:
    name = getattr(tokenizer_or_name, "name_or_path", "") or str(tokenizer_or_name)
    return "Qwen3" in name


def is_gemma3n(tokenizer_or_name) -> bool:
    name = getattr(tokenizer_or_name, "name_or_path", "") or str(tokenizer_or_name)
    return "gemma-3n" in name.lower()


def build_prompt(tokenizer, original: str) -> str:
    if is_qwen3(tokenizer):
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Original text:\n{original}{PROMPT_FOOTER}"},
        ]
    elif is_smollm3(tokenizer):
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Original text:\n{original}{PROMPT_FOOTER}"},
        ]
    else:
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": f"Original text:\n{original}{PROMPT_FOOTER}",
            },
        ]
    if hasattr(tokenizer, "apply_chat_template"):
        if is_qwen3(tokenizer):
            try:
                return tokenizer.apply_chat_template(
                    messages,
                    tokenize=False,
                    add_generation_prompt=True,
                    enable_thinking=True,
                )
            except TypeError:
                return tokenizer.apply_chat_template(
                    messages, tokenize=False, add_generation_prompt=True
                )
        return tokenizer.apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True
        )
    return f"{SYSTEM_PROMPT}\n\nOriginal text:\n{original}{PROMPT_FOOTER}"


def generate_causal(model, tokenizer, device: str, text: str, max_tokens: int) -> str:
    prompt_text = build_prompt(tokenizer, text)
    inputs = tokenizer(prompt_text, return_tensors="pt")
    inputs = {k: v.to(device) for k, v in inputs.items()}
    input_len = int(inputs["input_ids"].shape[-1])
    with torch.inference_mode():
        output_ids = model.generate(
            **inputs,
            max_length=input_len + max_tokens,
            do_sample=False,
        )
    generated = output_ids[0][input_len:]
    if is_qwen3(tokenizer):
        output_ids_list = generated.tolist()
        try:
            index = len(output_ids_list) - output_ids_list[::-1].index(
                QWEN3_THINK_END_TOKEN_ID
            )
        except ValueError:
            index = 0
        content_ids = output_ids_list[index:]
        return tokenizer.decode(content_ids, skip_special_tokens=True).strip()
    return tokenizer.decode(generated, skip_special_tokens=True).strip()


def generate_t5(model, tokenizer, device: str, text: str, max_tokens: int) -> str:
    prompt_text = f"{T5_PREFIX}{text}"
    inputs = tokenizer(prompt_text, return_tensors="pt")
    inputs = {k: v.to(device) for k, v in inputs.items()}
    with torch.inference_mode():
        output_ids = model.generate(
            **inputs,
            max_length=max_tokens,
        )
    return tokenizer.decode(output_ids[0], skip_special_tokens=True).strip()


def generate_gemma3n(model, processor, device: str, text: str, max_tokens: int) -> str:
    messages = [
        {"role": "system", "content": [{"type": "text", "text": SYSTEM_PROMPT}]},
        {
            "role": "user",
            "content": [
                {"type": "text", "text": f"Original text:\n{text}{PROMPT_FOOTER}"}
            ],
        },
    ]
    inputs = processor.apply_chat_template(
        messages,
        add_generation_prompt=True,
        tokenize=True,
        return_dict=True,
        return_tensors="pt",
    )
    inputs = {k: v.to(device) for k, v in inputs.items()}
    input_len = int(inputs["input_ids"].shape[-1])
    with torch.inference_mode():
        output_ids = model.generate(
            **inputs,
            max_new_tokens=max_tokens,
            do_sample=False,
        )
    generated_ids = output_ids[:, input_len:]
    decoded = processor.batch_decode(generated_ids, skip_special_tokens=True)
    return (decoded[0] if decoded else "").strip()


def generate_mlc(engine, model_name: str, text: str, max_tokens: int) -> str:
    messages = [
        {"role": "system", "content": SYSTEM_PROMPT},
        {"role": "user", "content": f"Original text:\n{text}{PROMPT_FOOTER}"},
    ]
    response = engine.chat.completions.create(
        messages=messages,
        model=model_name,
        stream=False,
        max_tokens=max_tokens,
    )
    choices = response.choices or []
    if not choices:
        return ""
    return (choices[0].message.content or "").strip()


def generate_ollama(
    model_name: str,
    text: str,
    max_tokens: int,
    host: str,
) -> str:
    payload = {
        "model": model_name,
        "stream": False,
        "think": False,
        "options": {
            "num_predict": max_tokens,
            "temperature": 0,
        },
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": f"Original text:\n{text}{PROMPT_FOOTER}",
            },
        ],
    }
    req = urllib_request.Request(
        f"{host.rstrip('/')}/api/chat",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib_request.urlopen(req) as response:
            body = json.loads(response.read().decode("utf-8"))
    except urllib_error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Ollama HTTP {exc.code}: {detail}") from exc
    except urllib_error.URLError as exc:
        raise RuntimeError(f"Failed to reach Ollama at {host}: {exc}") from exc

    message = body.get("message") or {}
    content = message.get("content") or ""
    return content.strip()


def judge_with_languagetool(
    tool: language_tool_python.LanguageTool, original: str, actual: str
) -> JudgeResult:
    if not actual.strip():
        return JudgeResult("fail", "empty_output")

    before_matches = tool.check(original)
    after_matches = tool.check(actual)

    if not before_matches:
        return JudgeResult("skip", "original_has_no_languagetool_issues")

    if not after_matches:
        return JudgeResult("pass", "candidate_has_no_languagetool_issues")

    lt_fixed = original
    while True:
        next_fixed = tool.correct(lt_fixed)
        if next_fixed == lt_fixed:
            break
        lt_fixed = next_fixed
    lt_remaining = tool.check(lt_fixed)
    if lt_remaining:
        return JudgeResult("skip", "languagetool_could_not_resolve_original")
    return JudgeResult("fail", "candidate_still_has_languagetool_issues")


def build_openai_cache_key(model: str, original: str, actual: str) -> str:
    payload = {
        "version": OPENAI_JUDGE_CACHE_VERSION,
        "judge_model": model,
        "original": original,
        "actual": actual,
    }
    encoded = json.dumps(payload, ensure_ascii=True, sort_keys=True).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def parse_json_object(text: str) -> dict:
    stripped = text.strip()
    if stripped.startswith("```"):
        lines = [line for line in stripped.splitlines() if not line.startswith("```")]
        stripped = "\n".join(lines).strip()
    return json.loads(stripped)


def judge_with_openai(
    client,
    cache: SqliteDict,
    model: str,
    original: str,
    actual: str,
    reasoning_effort: str,
) -> JudgeResult:
    if not actual.strip():
        return JudgeResult("fail", "empty_output")

    cache_key = build_openai_cache_key(model, original, actual)
    cached = cache.get(cache_key)
    if cached is not None:
        return JudgeResult(
            str(cached["verdict"]),
            str(cached["reason"]),
            cached=True,
        )

    prompt = (
        f"Original text:\n{original}\n\n"
        f"Candidate correction:\n{actual}\n"
    )
    response = client.chat.completions.create(
        model=model,
        messages=[
            {"role": "system", "content": OPENAI_JUDGE_SYSTEM_PROMPT},
            {"role": "user", "content": prompt},
        ],
        response_format={"type": "json_object"},
        reasoning_effort=reasoning_effort,
        max_completion_tokens=300,
    )
    content = response.choices[0].message.content or "{}"
    parsed = parse_json_object(content)
    verdict = str(parsed.get("verdict", "")).strip().lower()
    if verdict not in {"pass", "fail", "skip"}:
        verdict = "skip"
    reason = str(parsed.get("reason", "unparseable_reason")).strip() or "unparseable_reason"
    record = {
        "judge_model": model,
        "original": original,
        "actual": actual,
        "verdict": verdict,
        "reason": reason,
        "response_id": getattr(response, "id", ""),
    }
    cache[cache_key] = record
    cache.commit()
    return JudgeResult(verdict, reason, cached=False)


def compare_judges(
    dataset_path: Path,
    limit: int,
    judges: dict[str, Callable[[str, str], JudgeResult]],
) -> int:
    stats = {
        name: {"correct": 0, "incorrect": 0, "skipped": 0, "total_cases": 0}
        for name in judges
    }
    rows = 0
    with dataset_path.open("r", encoding="utf-8") as handle:
        reader = csv.reader(handle, delimiter="\t")
        for row in reader:
            if len(row) < 2:
                continue
            if limit and rows >= limit:
                break
            original = row[0].strip()
            expected = row[1].strip()
            rows += 1

            cases = [("positive_target", expected, "pass")]
            if original != expected:
                cases.append(("negative_original", original, "fail"))

            for _case_name, candidate, gold_verdict in cases:
                for judge_name, judge_fn in judges.items():
                    result = judge_fn(original, candidate)
                    stat = stats[judge_name]
                    stat["total_cases"] += 1
                    if result.verdict == "skip":
                        stat["skipped"] += 1
                    elif result.verdict == gold_verdict:
                        stat["correct"] += 1
                    else:
                        stat["incorrect"] += 1

    print("---")
    print(f"Judge comparison rows: {rows}")
    best_name = None
    best_score = None
    for judge_name, stat in stats.items():
        decided = stat["correct"] + stat["incorrect"]
        accuracy = (stat["correct"] / decided) if decided else 0.0
        coverage = (decided / stat["total_cases"]) if stat["total_cases"] else 0.0
        score = (accuracy, coverage, stat["correct"])
        print(
            f"{judge_name}: correct={stat['correct']} incorrect={stat['incorrect']} "
            f"skipped={stat['skipped']} decided={decided} total_cases={stat['total_cases']} "
            f"accuracy={accuracy:.4f} coverage={coverage:.4f}"
        )
        if best_score is None or score > best_score:
            best_name = judge_name
            best_score = score

    if best_name is not None:
        print(f"Best judge: {best_name}")
    return 0


def ensure_java_available() -> None:
    java_cmd = shutil.which("java")
    java_version = os.popen("java -version 2>&1").read() if java_cmd else ""
    if java_cmd is None or "Unable to locate a Java Runtime" in java_version:
        for openjdk_home in (
            "/Applications/Android Studio.app/Contents/jbr/Contents/Home",
            "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home",
        ):
            java_bin = f"{openjdk_home}/bin"
            if os.path.exists(java_bin):
                os.environ["JAVA_HOME"] = openjdk_home
                os.environ["PATH"] = f"{java_bin}:{os.environ.get('PATH','')}"
                break


def main() -> int:
    load_dotenv(dotenv_path=Path(".env"), override=False)

    parser = argparse.ArgumentParser(description="Evaluate LLM output with LanguageTool.")
    parser.add_argument(
        "--dataset",
        default="datasets/C4_200M.tsv-00000-of-00010",
        help="TSV with original text in column 1 and corrected text in column 2.",
    )
    parser.add_argument("--limit", type=int, default=100)
    parser.add_argument("--model", default="google/gemma-3-1b-it")
    parser.add_argument(
        "--adapter",
        default="",
        help="Optional PEFT adapter path for causal models.",
    )
    parser.add_argument(
        "--model-type",
        choices=["causal", "t5", "mlc", "ollama"],
        default="causal",
        help="Model type: causal (Gemma), t5 (CoEdit), mlc (Llama via MLC), or ollama.",
    )
    parser.add_argument(
        "--ollama-host",
        default="http://127.0.0.1:11434",
        help="Ollama HTTP endpoint for --model-type ollama.",
    )
    parser.add_argument("--max-tokens", type=int, default=256)
    parser.add_argument(
        "--exact-match",
        action="store_true",
        help="Score by exact match against dataset column 2 instead of LanguageTool-based judging.",
    )
    parser.add_argument(
        "--judge",
        choices=["languagetool", "openai"],
        default="languagetool",
        help="Judge to score generated outputs when --exact-match is not set.",
    )
    parser.add_argument(
        "--compare-judges",
        action="store_true",
        help="Benchmark LanguageTool and OpenAI judges directly on dataset source/target pairs and exit.",
    )
    parser.add_argument(
        "--openai-judge-model",
        default="gpt-5.4",
        help="OpenAI model used for the OpenAI judge.",
    )
    parser.add_argument(
        "--openai-judge-cache",
        default="runs/openai_judge_cache.sqlite",
        help="SqliteDict cache path for OpenAI judge decisions.",
    )
    parser.add_argument(
        "--openai-judge-reasoning-effort",
        choices=["low", "medium", "high"],
        default="low",
        help="Reasoning effort for the OpenAI judge.",
    )
    args = parser.parse_args()

    dataset_path = Path(args.dataset)
    if not dataset_path.exists():
        raise FileNotFoundError(f"Dataset not found at '{dataset_path}'.")

    judge_cache = None
    judge_client = None
    tool = None
    judges: dict[str, Callable[[str, str], JudgeResult]] = {}

    if args.compare_judges or (not args.exact_match and args.judge == "languagetool"):
        ensure_java_available()
        tool = language_tool_python.LanguageTool("en-US")
        judges["languagetool"] = lambda original, actual: judge_with_languagetool(
            tool, original, actual
        )

    if args.compare_judges or (not args.exact_match and args.judge == "openai"):
        api_key = os.environ.get("OPENAI_API_KEY")
        if not api_key:
            raise RuntimeError(
                "OPENAI_API_KEY is required for the OpenAI judge but is not set."
            )
        from openai import OpenAI

        cache_path = Path(args.openai_judge_cache)
        cache_path.parent.mkdir(parents=True, exist_ok=True)
        judge_client = OpenAI(api_key=api_key)
        judge_cache = SqliteDict(str(cache_path), autocommit=False)
        judges["openai"] = lambda original, actual: judge_with_openai(
            judge_client,
            judge_cache,
            args.openai_judge_model,
            original,
            actual,
            args.openai_judge_reasoning_effort,
        )

    if args.compare_judges:
        try:
            return compare_judges(dataset_path, args.limit, judges)
        finally:
            if judge_cache is not None:
                judge_cache.close()

    device, dtype = select_device()
    model = None
    tokenizer = None
    engine = None
    if args.model_type == "mlc":
        try:
            from mlc_llm import MLCEngine
        except Exception as exc:
            raise RuntimeError(
                "Failed to import mlc_llm. Install with 'uv add mlc-llm'."
            ) from exc
        engine = MLCEngine(args.model)
        generate_fn = lambda _m, _t, _d, text, max_tokens: generate_mlc(  # noqa: E731
            engine, args.model, text, max_tokens
        )
    elif args.model_type == "ollama":
        generate_fn = lambda _m, _t, _d, text, max_tokens: generate_ollama(  # noqa: E731
            args.model, text, max_tokens, args.ollama_host
        )
    else:
        if args.model_type == "t5":
            tokenizer = AutoTokenizer.from_pretrained(args.model)
            try:
                model = T5ForConditionalGeneration.from_pretrained(args.model, dtype=dtype)
            except TypeError:
                model = T5ForConditionalGeneration.from_pretrained(
                    args.model, torch_dtype=dtype
                )
            generate_fn = generate_t5
        else:
            if is_gemma3n(args.model):
                tokenizer = AutoProcessor.from_pretrained(args.model)
                model = Gemma3nForConditionalGeneration.from_pretrained(
                    args.model,
                    torch_dtype="auto",
                    device_map="auto",
                )
                generate_fn = generate_gemma3n
            elif is_qwen3(args.model):
                tokenizer = AutoTokenizer.from_pretrained(args.model)
                model = AutoModelForCausalLM.from_pretrained(
                    args.model,
                    torch_dtype="auto",
                    device_map="auto",
                )
                generate_fn = generate_causal
            else:
                tokenizer = AutoTokenizer.from_pretrained(args.model)
                try:
                    model = AutoModelForCausalLM.from_pretrained(args.model, dtype=dtype)
                except TypeError:
                    model = AutoModelForCausalLM.from_pretrained(
                        args.model, torch_dtype=dtype
                    )
                generate_fn = generate_causal
            if args.adapter:
                try:
                    from peft import PeftModel
                except Exception as exc:
                    raise RuntimeError(
                        "Failed to import peft for adapter loading. Install with 'uv pip install peft'."
                    ) from exc
                model = PeftModel.from_pretrained(model, args.adapter)
        if is_qwen3(args.model) or is_gemma3n(args.model):
            device = str(model.device)
            print("Using device:", device)
        else:
            model.to(device)
        model.eval()

    total = 0
    passed = 0
    failed = 0
    skipped = 0
    timings = []

    with dataset_path.open("r", encoding="utf-8") as handle:
        reader = csv.reader(handle, delimiter="\t")
        for row in reader:
            if len(row) < 2:
                continue
            if args.limit and total >= args.limit:
                break
            original = row[0]
            expected = row[1]
            total += 1
            if total > 0 and total % 10 == 0:
                print(f"Processed {total} examples...")

            start_time = time.perf_counter()
            actual = generate_fn(model, tokenizer, device, original, args.max_tokens)
            timings.append(time.perf_counter() - start_time)

            if args.exact_match:
                if actual.strip() == expected.strip():
                    passed += 1
                else:
                    failed += 1
                continue

            judge_fn = judges[args.judge]
            result = judge_fn(original, actual)
            if result.verdict == "pass":
                passed += 1
            elif result.verdict == "fail":
                failed += 1
            else:
                skipped += 1

    timings.sort()
    print("---")
    print(f"Total: {total}")
    print(f"Passed: {passed}")
    print(f"Failed: {failed}")
    print(f"Skipped: {skipped}")
    if timings:
        def percentile(values, pct):
            if not values:
                return 0.0
            if pct <= 0:
                return values[0]
            if pct >= 100:
                return values[-1]
            idx = int(round((pct / 100.0) * (len(values) - 1)))
            return values[idx]

        p50 = percentile(timings, 50)
        p90 = percentile(timings, 90)
        p99 = percentile(timings, 99)
        print(f"Time p50: {p50:.4f}s")
        print(f"Time p90: {p90:.4f}s")
        print(f"Time p99: {p99:.4f}s")
    if engine is not None:
        try:
            engine.terminate()
        except Exception:
            pass
    if judge_cache is not None:
        judge_cache.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
