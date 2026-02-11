#!/usr/bin/env python3
"""Evaluate grammar correction using LanguageTool as judge."""

from __future__ import annotations

import argparse
import csv
from pathlib import Path
import os
import shutil
import time

import language_tool_python
import torch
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
            {"role": "system", "content": [{"type": "text", "text": SYSTEM_PROMPT}]},
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": f"Original text:\n{original}{PROMPT_FOOTER}"}
                ],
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


def main() -> int:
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
        choices=["causal", "t5", "mlc"],
        default="causal",
        help="Model type: causal (Gemma), t5 (CoEdit), or mlc (Llama via MLC).",
    )
    parser.add_argument("--max-tokens", type=int, default=256)
    parser.add_argument(
        "--exact-match",
        action="store_true",
        help="Score by exact match against dataset column 2 instead of LanguageTool-based judging.",
    )
    args = parser.parse_args()

    dataset_path = Path(args.dataset)
    if not dataset_path.exists():
        raise FileNotFoundError(f"Dataset not found at '{dataset_path}'.")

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

    if shutil.which("java") is None or "Unable to locate a Java Runtime" in os.popen("java -version 2>&1").read():
        openjdk_home = "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home"
        java_bin = f"{openjdk_home}/bin"
        if os.path.exists(java_bin):
            os.environ["JAVA_HOME"] = openjdk_home
            os.environ["PATH"] = f"{java_bin}:{os.environ.get('PATH','')}"

    tool = None
    if not args.exact_match:
        tool = language_tool_python.LanguageTool("en-US")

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
            original = row[0]
            expected = row[1]
            total += 1
            if total > 0 and total % 10 == 0:
                print(f"Processed {total} examples...")
            if args.limit and total > args.limit:
                break

            start_time = time.perf_counter()
            actual = generate_fn(model, tokenizer, device, original, args.max_tokens)
            timings.append(time.perf_counter() - start_time)

            if args.exact_match:
                if actual.strip() == expected.strip():
                    passed += 1
                else:
                    failed += 1
                continue

            before_matches = tool.check(original)
            after_matches = tool.check(actual)

            if not before_matches:
                skipped += 1
                continue

            if not after_matches:
                passed += 1
                continue

            lt_fixed = original
            while True:
                next_fixed = tool.correct(lt_fixed)
                if next_fixed == lt_fixed:
                    break
                lt_fixed = next_fixed
            lt_remaining = tool.check(lt_fixed)
            if lt_remaining:
                skipped += 1
            else:
                failed += 1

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
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
