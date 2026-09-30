#!/usr/bin/env python3
"""Fine-tuning pipeline for grammar correction on TSV datasets.

Each TSV row is expected to contain:
  column 1: source text with grammar issues
  column 2: corrected text

Example (full fine-tuning):
  python batch_checker/finetune.py \
    --dataset datasets/C4_200M.tsv-00000-of-00010 \
    --model HuggingFaceTB/SmolLM3-3B \
    --output-dir runs/smollm3-grammar-full \
    --train-mode full \
    --max-samples 200000
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
from typing import Iterable


SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes to the text to correct any grammar and spelling errors.
The text may be incomplete, so please refrain from making any changes beyond the end of the text.
Do not put a period at the end of the corrected text."""
PROMPT_FOOTER = "\n\nCorrected text:"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Fine-tune a causal LLM (SmolLM recommended) on TSV grammar data."
    )
    parser.add_argument(
        "--dataset",
        action="append",
        required=True,
        help="TSV file path or glob. Repeat for multiple inputs.",
    )
    parser.add_argument("--model", default="HuggingFaceTB/SmolLM3-3B")
    parser.add_argument("--output-dir", default="runs/smollm-lora")
    parser.add_argument("--split-dir", default="")
    parser.add_argument(
        "--existing-split-dir",
        default="",
        help="Use prebuilt train/val/test JSONL files from this directory instead of rebuilding splits.",
    )
    parser.add_argument("--max-samples", type=int, default=0, help="0 means no limit.")
    parser.add_argument("--val-ratio", type=float, default=0.05)
    parser.add_argument("--test-ratio", type=float, default=0.05)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--dedupe", action="store_true")
    parser.add_argument("--max-length", type=int, default=512)
    parser.add_argument("--batch-size", type=int, default=4)
    parser.add_argument("--eval-batch-size", type=int, default=4)
    parser.add_argument("--grad-accum", type=int, default=8)
    parser.add_argument("--epochs", type=float, default=2.0)
    parser.add_argument("--learning-rate", type=float, default=2e-4)
    parser.add_argument("--warmup-ratio", type=float, default=0.03)
    parser.add_argument("--weight-decay", type=float, default=0.0)
    parser.add_argument(
        "--dtype",
        choices=["auto", "float16", "float32", "bfloat16"],
        default="auto",
        help="Model dtype. On MPS, float32 is the safest option for stable training metrics.",
    )
    parser.add_argument("--log-steps", type=int, default=20)
    parser.add_argument("--save-steps", type=int, default=200)
    parser.add_argument("--eval-steps", type=int, default=200)
    parser.add_argument("--max-steps", type=int, default=-1, help="If > 0, overrides epochs.")
    parser.add_argument(
        "--early-stopping-patience",
        type=int,
        default=0,
        help="Number of eval checks with no improvement before stopping. 0 disables early stopping.",
    )
    parser.add_argument(
        "--early-stopping-threshold",
        type=float,
        default=0.0,
        help="Minimum eval_loss improvement required to reset patience.",
    )
    parser.add_argument(
        "--train-mode",
        choices=["full", "lora"],
        default="full",
        help="Train all model weights (full) or only LoRA adapters (lora).",
    )
    parser.add_argument("--lora-r", type=int, default=16)
    parser.add_argument("--lora-alpha", type=int, default=32)
    parser.add_argument("--lora-dropout", type=float, default=0.05)
    parser.add_argument(
        "--lora-target-modules",
        default="q_proj,k_proj,v_proj,o_proj,gate_proj,up_proj,down_proj",
        help="Comma-separated module names.",
    )
    parser.add_argument("--gradient-checkpointing", action="store_true")
    parser.add_argument(
        "--torch-compile",
        action="store_true",
        help="Compile the model with torch.compile after adapter wrapping.",
    )
    parser.add_argument("--resume-from-checkpoint", default="")
    parser.add_argument("--num-workers", type=int, default=0)
    parser.add_argument(
        "--device",
        choices=["auto", "mps", "cpu", "cuda"],
        default="auto",
        help="Execution device. Use mps to force Apple Metal.",
    )
    parser.add_argument(
        "--mlflow-tracking-uri",
        default="http://127.0.0.1:5000",
        help="MLflow tracking URI.",
    )
    parser.add_argument(
        "--mlflow-experiment",
        default="grammar-checker",
        help="MLflow experiment name.",
    )
    parser.add_argument(
        "--mlflow-run-name",
        default="",
        help="Optional MLflow run name.",
    )
    parser.add_argument(
        "--save-splits-only",
        action="store_true",
        help="Only build train/val/test JSONL splits and exit.",
    )
    return parser.parse_args()


def resolve_dataset_paths(patterns: list[str]) -> list[Path]:
    paths: list[Path] = []
    for pattern in patterns:
        candidate = Path(pattern)
        if candidate.exists():
            paths.append(candidate)
            continue
        matches = sorted(Path().glob(pattern))
        paths.extend(matches)
    unique_paths = sorted({p.resolve() for p in paths})
    if not unique_paths:
        raise FileNotFoundError(f"No dataset files found from patterns: {patterns}")
    return unique_paths


def iter_tsv_rows(paths: Iterable[Path]) -> Iterable[tuple[str, str]]:
    for path in paths:
        with path.open("r", encoding="utf-8") as handle:
            reader = csv.reader(handle, delimiter="\t")
            for row in reader:
                if len(row) < 2:
                    continue
                source = row[0].strip()
                target = row[1].strip()
                if not source or not target:
                    continue
                yield source, target


def _split_bucket(source: str, target: str, val_ratio: float, test_ratio: float, seed: int) -> str:
    key = f"{source}\t{target}\t{seed}".encode("utf-8")
    value = int(hashlib.sha1(key).hexdigest()[:12], 16) / float(0xFFFFFFFFFFFF)
    if value < test_ratio:
        return "test"
    if value < test_ratio + val_ratio:
        return "val"
    return "train"


def build_splits(args: argparse.Namespace, dataset_paths: list[Path]) -> dict[str, Path]:
    out_dir = Path(args.split_dir) if args.split_dir else Path(args.output_dir) / "splits"
    out_dir.mkdir(parents=True, exist_ok=True)
    split_paths = {
        "train": out_dir / "train.jsonl",
        "val": out_dir / "val.jsonl",
        "test": out_dir / "test.jsonl",
    }

    handles = {name: path.open("w", encoding="utf-8") for name, path in split_paths.items()}
    seen: set[str] | None = set() if args.dedupe else None
    counts = {name: 0 for name in split_paths}
    processed = 0

    try:
        for source, target in iter_tsv_rows(dataset_paths):
            if args.max_samples and processed >= args.max_samples:
                break
            processed += 1

            if seen is not None:
                key = f"{source}\t{target}"
                if key in seen:
                    continue
                seen.add(key)

            bucket = _split_bucket(source, target, args.val_ratio, args.test_ratio, args.seed)
            handles[bucket].write(json.dumps({"source": source, "target": target}, ensure_ascii=True) + "\n")
            counts[bucket] += 1

            if processed % 10000 == 0:
                print(
                    f"Prepared {processed} rows "
                    f"(train={counts['train']}, val={counts['val']}, test={counts['test']})"
                )
    finally:
        for handle in handles.values():
            handle.close()

    print("Split build complete.")
    print(f"train={counts['train']} val={counts['val']} test={counts['test']}")
    return split_paths


def is_smollm3(tokenizer) -> bool:
    name = getattr(tokenizer, "name_or_path", "") or ""
    return any(tag in name for tag in ("SmolLM3", "SmolLM2", "SmolLM"))


def is_qwen3(tokenizer_or_name) -> bool:
    name = getattr(tokenizer_or_name, "name_or_path", "") or str(tokenizer_or_name)
    return "Qwen3" in name


def resolve_lora_target_modules(model, requested_modules: list[str]) -> list[str]:
    requested = tuple(requested_modules)
    resolved: list[str] = []
    for name, module in model.named_modules():
        if not name.startswith("model.language_model.layers."):
            continue
        if module.__class__.__name__ != "Linear":
            continue
        if name.endswith(requested):
            resolved.append(name)
    return resolved


def build_prompt(tokenizer, source: str) -> str:
    # Keep this aligned with batch_checker/lt_eval.py prompt behavior.
    if is_qwen3(tokenizer):
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Original text:\n{source}{PROMPT_FOOTER}"},
        ]
    elif is_smollm3(tokenizer):
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Original text:\n{source}{PROMPT_FOOTER}"},
        ]
    else:
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": f"Original text:\n{source}{PROMPT_FOOTER}",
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
    return f"{SYSTEM_PROMPT}\n\nOriginal text:\n{source}{PROMPT_FOOTER}"


def main() -> int:
    os.environ["PYTORCH_MPS_HIGH_WATERMARK_RATIO"] = "0.0"
    args = parse_args()
    if args.val_ratio < 0 or args.test_ratio < 0 or args.val_ratio + args.test_ratio >= 1:
        raise ValueError("Invalid split ratios. Need val_ratio >= 0, test_ratio >= 0, val_ratio+test_ratio < 1.")

    if args.existing_split_dir:
        split_root = Path(args.existing_split_dir)
        split_paths = {
            "train": split_root / "train.jsonl",
            "val": split_root / "val.jsonl",
            "test": split_root / "test.jsonl",
        }
        missing = [str(path) for path in split_paths.values() if not path.exists()]
        if missing:
            raise FileNotFoundError(
                f"Missing split files in existing split dir: {missing}"
            )
        print(f"Using existing splits from {split_root}")
    else:
        dataset_paths = resolve_dataset_paths(args.dataset)
        print(f"Using {len(dataset_paths)} dataset file(s).")

        split_paths = build_splits(args, dataset_paths)
        if args.save_splits_only:
            print("Exiting after split generation because --save-splits-only was set.")
            return 0

    try:
        import torch
        from datasets import load_dataset
        from transformers import (
            AutoModelForCausalLM,
            AutoTokenizer,
            EarlyStoppingCallback,
            DataCollatorForSeq2Seq,
            Trainer,
            TrainingArguments,
        )
    except Exception as exc:
        raise RuntimeError(
            "Missing training dependencies. Install with: "
            "'uv pip install datasets peft accelerate transformers torch'"
        ) from exc

    os.environ["MLFLOW_TRACKING_URI"] = args.mlflow_tracking_uri
    os.environ["MLFLOW_EXPERIMENT_NAME"] = args.mlflow_experiment
    if args.mlflow_run_name:
        os.environ["MLFLOW_RUN_NAME"] = args.mlflow_run_name

    tokenizer = AutoTokenizer.from_pretrained(args.model)
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token

    if args.device == "cuda":
        if not torch.cuda.is_available():
            raise RuntimeError("Requested --device cuda but CUDA is not available.")
        device = "cuda"
    elif args.device == "mps":
        if not torch.backends.mps.is_available():
            raise RuntimeError("Requested --device mps but MPS is not available.")
        device = "mps"
    elif args.device == "cpu":
        device = "cpu"
    else:
        if torch.cuda.is_available():
            device = "cuda"
        elif torch.backends.mps.is_available():
            device = "mps"
        else:
            device = "cpu"

    if args.dtype == "float16":
        model_dtype = torch.float16
    elif args.dtype == "float32":
        model_dtype = torch.float32
    elif args.dtype == "bfloat16":
        model_dtype = torch.bfloat16
    elif device == "cuda":
        model_dtype = torch.bfloat16
    elif device == "mps":
        model_dtype = torch.float16
    else:
        model_dtype = torch.float32

    print(f"Loading model '{args.model}' on {device}...")
    model = AutoModelForCausalLM.from_pretrained(args.model, torch_dtype=model_dtype)
    model.to(device)
    model.config.use_cache = False
    model.config.pad_token_id = tokenizer.pad_token_id

    if args.gradient_checkpointing:
        model.gradient_checkpointing_enable()

    if args.train_mode == "lora":
        try:
            from peft import LoraConfig, TaskType, get_peft_model
        except Exception as exc:
            raise RuntimeError(
                "LoRA mode requires peft. Install with: 'uv pip install peft'"
            ) from exc
        requested_modules = [
            item.strip() for item in args.lora_target_modules.split(",") if item.strip()
        ]
        target_modules = resolve_lora_target_modules(model, requested_modules)
        if not target_modules:
            raise RuntimeError(
                f"No supported LoRA target modules found for requested names: {requested_modules}"
            )
        print(f"Resolved {len(target_modules)} LoRA target modules.")
        lora_cfg = LoraConfig(
            task_type=TaskType.CAUSAL_LM,
            r=args.lora_r,
            lora_alpha=args.lora_alpha,
            lora_dropout=args.lora_dropout,
            target_modules=target_modules,
            bias="none",
        )
        model = get_peft_model(model, lora_cfg)
        model.print_trainable_parameters()
    else:
        total = sum(p.numel() for p in model.parameters())
        trainable = sum(p.numel() for p in model.parameters() if p.requires_grad)
        pct = 100.0 * trainable / max(total, 1)
        print(f"Full fine-tuning enabled: trainable={trainable:,} / total={total:,} ({pct:.2f}%)")

    if args.torch_compile:
        os.environ.setdefault("TORCHINDUCTOR_FX_GRAPH_CACHE", "1")
        print("Compiling model with torch.compile()...")
        model = torch.compile(model)

    data_files = {"train": str(split_paths["train"])}
    if split_paths["val"].stat().st_size > 0:
        data_files["validation"] = str(split_paths["val"])
    if split_paths["test"].stat().st_size > 0:
        data_files["test"] = str(split_paths["test"])
    dataset = load_dataset("json", data_files=data_files)

    def tokenize_example(example):
        prompt = build_prompt(tokenizer, example["source"])
        target = example["target"]
        if tokenizer.eos_token:
            target = target + tokenizer.eos_token

        prompt_ids = tokenizer(prompt, add_special_tokens=False)["input_ids"]
        target_ids = tokenizer(target, add_special_tokens=False)["input_ids"]

        input_ids = prompt_ids + target_ids
        labels = ([-100] * len(prompt_ids)) + target_ids

        if len(input_ids) > args.max_length:
            input_ids = input_ids[: args.max_length]
            labels = labels[: args.max_length]

        attention_mask = [1] * len(input_ids)
        return {"input_ids": input_ids, "attention_mask": attention_mask, "labels": labels}

    tokenized = dataset.map(
        tokenize_example,
        remove_columns=["source", "target"],
        num_proc=None,
        desc="Tokenizing",
    )
    tokenized = tokenized.filter(
        lambda row: any(label != -100 for label in row["labels"]),
        desc="Filtering empty target rows",
    )

    has_eval = "validation" in tokenized and len(tokenized["validation"]) > 0
    use_early_stopping = has_eval and args.early_stopping_patience > 0
    save_steps = args.save_steps
    if use_early_stopping and args.save_steps != args.eval_steps:
        # Required by load_best_model_at_end with step-based eval/save.
        save_steps = args.eval_steps
        print(
            f"Adjusted save_steps to {save_steps} to match eval_steps for early stopping."
        )
    training_args = TrainingArguments(
        output_dir=args.output_dir,
        per_device_train_batch_size=args.batch_size,
        per_device_eval_batch_size=args.eval_batch_size,
        gradient_accumulation_steps=args.grad_accum,
        learning_rate=args.learning_rate,
        num_train_epochs=args.epochs,
        max_steps=args.max_steps,
        warmup_ratio=args.warmup_ratio,
        weight_decay=args.weight_decay,
        logging_strategy="steps",
        logging_steps=args.log_steps,
        save_strategy="steps",
        save_steps=save_steps,
        eval_strategy="steps" if has_eval else "no",
        eval_steps=args.eval_steps if has_eval else None,
        load_best_model_at_end=use_early_stopping,
        metric_for_best_model="eval_loss" if use_early_stopping else None,
        greater_is_better=False if use_early_stopping else None,
        report_to=["mlflow"],
        remove_unused_columns=False,
        dataloader_num_workers=args.num_workers,
        dataloader_pin_memory=(device == "cuda"),
        fp16=False,
        bf16=(device == "cuda"),
        use_cpu=(device == "cpu"),
        run_name=args.mlflow_run_name or Path(args.output_dir).name,
    )

    callbacks = []
    if use_early_stopping:
        callbacks.append(
            EarlyStoppingCallback(
                early_stopping_patience=args.early_stopping_patience,
                early_stopping_threshold=args.early_stopping_threshold,
            )
        )

    trainer = Trainer(
        model=model,
        args=training_args,
        train_dataset=tokenized["train"],
        eval_dataset=tokenized["validation"] if has_eval else None,
        processing_class=tokenizer,
        callbacks=callbacks,
        data_collator=DataCollatorForSeq2Seq(
            tokenizer=tokenizer,
            model=model,
            padding=True,
            label_pad_token_id=-100,
            return_tensors="pt",
        ),
    )

    resume = args.resume_from_checkpoint or None
    trainer.train(resume_from_checkpoint=resume)

    if args.train_mode == "lora":
        out_path = Path(args.output_dir) / "adapter"
        label = "LoRA adapter + tokenizer"
    else:
        out_path = Path(args.output_dir) / "final_model"
        label = "full model + tokenizer"

    out_path.mkdir(parents=True, exist_ok=True)
    trainer.model.save_pretrained(out_path)
    tokenizer.save_pretrained(out_path)
    print(f"Saved {label} to {out_path}")

    has_test = "test" in tokenized and len(tokenized["test"]) > 0
    metrics = trainer.evaluate(tokenized["test"]) if has_test else {}
    if metrics:
        metrics_path = Path(args.output_dir) / "test_metrics.json"
        metrics_path.write_text(json.dumps(metrics, indent=2), encoding="utf-8")
        print(f"Saved test metrics to {metrics_path}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
