#!/usr/bin/env python3
"""Batch grammar check using Hugging Face Transformers.

Usage:
  python batch_checker/check.py \
    --dataset datasets/C4_200M.tsv-00000-of-00010 \
"""

from __future__ import annotations

import argparse
import csv
import sys
from pathlib import Path
import re
from typing import Iterable, Tuple


SUGGESTION_QUOTE_RE = re.compile(r"""["'`]+(.*?)["'`]+""")

SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes to the text to correct any grammar and spelling errors.
The text may be incomplete, so please refrain from making any changes beyond the end of the text.
Do not put a period at the end of the corrected text."""

PROMPT_FOOTER = "\n\nCorrected text:"


def select_device(device: str):
    import torch

    if device == "auto":
        if torch.backends.mps.is_available():
            return "mps"
        if torch.cuda.is_available():
            return "cuda"
        return "cpu"

    if device.startswith("cuda") and not torch.cuda.is_available():
        if torch.backends.mps.is_available():
            return "mps"
        return "cpu"

    if device == "mps" and not torch.backends.mps.is_available():
        if torch.cuda.is_available():
            return "cuda"
        return "cpu"

    return device


def select_dtype(device: str, dtype: str):
    import torch

    if device == "mps":
        if dtype in {"float16", "bfloat16"}:
            return torch.float16
        return torch.float32
    if device == "cpu":
        return torch.float32
    if dtype == "float16":
        return torch.float16
    if dtype == "float32":
        return torch.float32
    return torch.bfloat16


def create_llm(model_id: str, device: str, dtype: str):
    """Create a Hugging Face model/tokenizer pair for chat-style generation."""
    try:
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer
    except Exception as exc:
        raise RuntimeError(
            "Failed to import transformers/torch. Install with 'uv add transformers torch'."
        ) from exc

    device = select_device(device)
    torch_dtype = select_dtype(device, dtype)

    tokenizer = AutoTokenizer.from_pretrained(model_id)
    try:
        model = AutoModelForCausalLM.from_pretrained(
            model_id,
            dtype=torch_dtype,
        )
    except TypeError:
        model = AutoModelForCausalLM.from_pretrained(
            model_id,
            torch_dtype=torch_dtype,
        )
    model.to(device)
    model.eval()
    return model, tokenizer, device


def build_generation_kwargs(
    max_tokens: int,
    temperature: float,
    top_k: int,
    input_len: int,
):
    kwargs = {"max_length": input_len + max_tokens}
    if temperature <= 0:
        kwargs["do_sample"] = False
        return kwargs
    kwargs["do_sample"] = True
    kwargs["temperature"] = temperature
    if top_k:
        kwargs["top_k"] = top_k
    return kwargs


def iter_dataset(path: Path) -> Iterable[Tuple[str, str]]:
    with path.open("r", encoding="utf-8") as handle:
        reader = csv.reader(handle, delimiter="\t")
        for row in reader:
            if not row:
                continue
            if len(row) < 2:
                continue
            yield row[0], row[1]


def parse_suggestion_text(text: str) -> str | None:
    match = SUGGESTION_QUOTE_RE.search(text)
    if not match:
        return None
    return match.group(1)


def normalize(text: str) -> str:
    return text.strip()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Batch grammar check with Hugging Face Transformers."
    )
    parser.add_argument(
        "--dataset",
        default="datasets/C4_200M.tsv-00000-of-00010",
        help="TSV with original text in column 1 and corrected text in column 2.",
    )
    parser.add_argument(
        "--model",
        default="google/gemma-3-1b-it",
        help="Hugging Face model id.",
    )
    parser.add_argument(
        "--device",
        default="auto",
        help="Device string for transformers pipeline (auto, mps, cuda, cuda:0, cpu).",
    )
    parser.add_argument(
        "--dtype",
        default="bfloat16",
        help="Torch dtype: bfloat16, float16, or float32.",
    )
    parser.add_argument("--limit", type=int, default=0, help="Process only first N rows.")
    parser.add_argument("--max-tokens", type=int, default=256)
    parser.add_argument("--temperature", type=float, default=0.0)
    parser.add_argument("--top-k", type=int, default=1)
    parser.add_argument(
        "--log-every", type=int, default=50, help="Print progress every N rows."
    )
    args = parser.parse_args()

    dataset_path = Path(args.dataset)
    if not dataset_path.exists():
        raise FileNotFoundError(
            f"Dataset not found at '{dataset_path}'. Expected datasets/C4_200M.tsv-00000-of-00010."
        )

    model, tokenizer, device = create_llm(args.model, args.device, args.dtype)

    passed = 0
    failed = 0
    processed = 0

    try:
        for original, expected in iter_dataset(dataset_path):
            processed += 1
            try:
                messages = [
                    {
                        "role": "system",
                        "content": [{"type": "text", "text": SYSTEM_PROMPT}],
                    },
                    {
                        "role": "user",
                        "content": [
                            {
                                "type": "text",
                                "text": f"Original text:\n{original}{PROMPT_FOOTER}",
                            }
                        ],
                    },
                ]
                if hasattr(tokenizer, "apply_chat_template"):
                    prompt_text = tokenizer.apply_chat_template(
                        messages,
                        tokenize=False,
                        add_generation_prompt=True,
                    )
                else:
                    prompt_text = f"{SYSTEM_PROMPT}\n\nOriginal text:\n{original}{PROMPT_FOOTER}"

                inputs = tokenizer(prompt_text, return_tensors="pt")
                inputs = {k: v.to(device) for k, v in inputs.items()}
                input_len = int(inputs["input_ids"].shape[-1])

                gen_kwargs = build_generation_kwargs(
                    args.max_tokens,
                    args.temperature,
                    args.top_k,
                    input_len,
                )
                import torch

                with torch.inference_mode():
                    output_ids = model.generate(**inputs, **gen_kwargs)
                generated = output_ids[0][input_len:]
                response = tokenizer.decode(generated, skip_special_tokens=True).strip()
            except Exception as exc:
                print(f"[error] row {processed}: {exc}", file=sys.stderr)
                failed += 1
                if args.log_every and processed % args.log_every == 0:
                    print(f"Processed={processed} Passed={passed} Failed={failed}")
                if args.limit and processed >= args.limit:
                    break
                continue

            if normalize(response) == normalize(expected):
                passed += 1
            else:
                failed += 1

            if args.log_every and processed % args.log_every == 0:
                print(f"Processed={processed} Passed={passed} Failed={failed}")

            if args.limit and processed >= args.limit:
                break
    finally:
        try:
            del model
        except Exception:
            pass

    print("---")
    print(f"Processed: {processed}")
    print(f"Passed: {passed}")
    print(f"Failed: {failed}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
