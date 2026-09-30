#!/usr/bin/env python3
"""Fine-tuning pipeline using mlx-lm for Apple Silicon (MPS).

Improved for higher accuracy with:
- Higher LoRA rank
- Targeting more modules
- Cosine learning rate schedule
- 16-bit precision training
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any

import mlx.core as mx
import mlx.optimizers as optim
from mlx_lm import load, lora
from mlx_lm.tuner.datasets import CacheDataset, load_dataset
from mlx_lm.tuner.trainer import TrainingArgs, train
import mlflow

# Constants from finetune.py
SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes to the text to correct any grammar and spelling errors.
The text may be incomplete, so please refrain from making any changes beyond the end of the text.
Do not put a period at the end of the corrected text."""
PROMPT_FOOTER = "\n\nCorrected text:"

def build_prompt(tokenizer, source: str) -> str:
    messages = [
        {"role": "system", "content": SYSTEM_PROMPT},
        {"role": "user", "content": f"Original text:\n{source}{PROMPT_FOOTER}"},
    ]
    if hasattr(tokenizer, "apply_chat_template"):
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        # Manually append the end-of-thought marker to train the model to skip thinking
        return prompt + "<channel|>"
    return f"{SYSTEM_PROMPT}\n\nOriginal text:\n{source}{PROMPT_FOOTER}<channel|>"

def prepare_mlx_data(args: argparse.Namespace, split_paths: dict[str, Path], tokenizer: Any):
    mlx_data_dir = Path(args.output_dir) / "mlx_data"
    mlx_data_dir.mkdir(parents=True, exist_ok=True)
    
    for name, path in split_paths.items():
        if not path.exists() or path.stat().st_size == 0:
            continue
        
        mlx_name = "valid" if name == "val" else name
        mlx_path = mlx_data_dir / f"{mlx_name}.jsonl"
        with path.open("r") as f_in, mlx_path.open("w") as f_out:
            for line in f_in:
                try:
                    data = json.loads(line)
                    prompt = build_prompt(tokenizer, data["source"])
                    target = data["target"]
                    eos = tokenizer.eos_token if hasattr(tokenizer, "eos_token") else ""
                    full_text = f"{prompt}{target}{eos}"
                    f_out.write(json.dumps({"text": full_text}) + "\n")
                except Exception:
                    continue
    return mlx_data_dir

class MLflowCallback:
    def on_train_loss_report(self, train_info: dict):
        mlflow.log_metrics({
            "train_loss": train_info["train_loss"],
            "lr": train_info["learning_rate"],
            "it_sec": train_info["iterations_per_second"],
            "tokens_sec": train_info["tokens_per_second"],
            "peak_mem_gb": train_info["peak_memory"],
        }, step=train_info["iteration"])

    def on_val_loss_report(self, val_info: dict):
        mlflow.log_metrics({
            "val_loss": val_info["val_loss"],
            "val_time_sec": val_info["val_time"],
        }, step=val_info["iteration"])

def main():
    parser = argparse.ArgumentParser(description="Fine-tune with mlx-lm and QLoRA.")
    parser.add_argument("--model", default="google/gemma-4-E2B-it")
    parser.add_argument("--existing-split-dir", required=True)
    parser.add_argument("--output-dir", default="runs/gemma4-mlx-lora")
    parser.add_argument("--max-steps", type=int, default=1000)
    parser.add_argument("--save-steps", type=int, default=100)
    parser.add_argument("--learning-rate", type=float, default=1e-5)
    parser.add_argument("--lr-warmup-steps", type=int, default=0)
    parser.add_argument("--batch-size", type=int, default=4)
    parser.add_argument("--grad-accum", type=int, default=1)
    parser.add_argument("--lora-layers", type=int, default=16)
    parser.add_argument("--lora-rank", type=int, default=16)
    parser.add_argument("--lora-keys", nargs="+", default=None, help="Specific modules to target (e.g. q_proj v_proj). Default targets all linear.")
    parser.add_argument("--mlflow-tracking-uri", default="sqlite:///mlflow.db")
    parser.add_argument("--mlflow-experiment", default="grammar-checker-mlx")
    parser.add_argument("--mlflow-run-name", default="")
    parser.add_argument("--resume-adapter-file", default=None)
    args = parser.parse_args()

    # Set up MLflow
    mlflow.set_tracking_uri(args.mlflow_tracking_uri)
    mlflow.set_experiment(args.mlflow_experiment)
    
    print(f"Loading model {args.model} via mlx-lm...")
    # Loading base 16-bit model (google/gemma-4-E2B-it) for better precision training
    model, tokenizer = load(args.model)
    
    # Prepare data for MLX-LM tuner
    split_root = Path(args.existing_split_dir)
    split_paths = {
        "train": split_root / "train.jsonl",
        "val": split_root / "val.jsonl",
    }
    data_dir = prepare_mlx_data(args, split_paths, tokenizer)
    
    # MLX-LM training initialization
    from types import SimpleNamespace
    lora_args = SimpleNamespace(
        data=str(data_dir),
        lora_parameters={"rank": args.lora_rank, "dropout": 0.05, "scale": 20.0, "keys": args.lora_keys},
        num_layers=args.lora_layers,
        fine_tune_type="lora",
        resume_adapter_file=args.resume_adapter_file,
        train=True,
        test=False,
        seed=42
    )
    
    # Convert linear layers to LoRA layers
    from mlx_lm.tuner.utils import linear_to_lora_layers, print_trainable_parameters
    model.freeze()
    linear_to_lora_layers(model, lora_args.num_layers, lora_args.lora_parameters)
    if args.resume_adapter_file:
        print(f"Loading adapter weights from {args.resume_adapter_file}...")
        model.load_weights(args.resume_adapter_file, strict=False)
    print_trainable_parameters(model)
    
    # Load dataset objects
    train_set, valid_set, _ = load_dataset(lora_args, tokenizer)
    
    training_args = TrainingArgs(
        batch_size=args.batch_size,
        iters=args.max_steps,
        val_batches=25,
        steps_per_report=10,
        steps_per_eval=args.save_steps,
        steps_per_save=args.save_steps,
        adapter_file=str(Path(args.output_dir) / "adapters.safetensors"),
        max_seq_length=512,
        grad_checkpoint=True, # Recommended for 16-bit model on large ranks
        grad_accumulation_steps=args.grad_accum,
    )
    
    # Learning rate schedule
    if args.lr_warmup_steps > 0:
        warmup_schedule = optim.linear_schedule(0, args.learning_rate, args.lr_warmup_steps)
        cosine_schedule = optim.cosine_decay(args.learning_rate, args.max_steps - args.lr_warmup_steps)
        lr_schedule = optim.join_schedules([warmup_schedule, cosine_schedule], [args.lr_warmup_steps])
    else:
        lr_schedule = optim.cosine_decay(args.learning_rate, args.max_steps)
        
    opt = optim.Adam(learning_rate=lr_schedule)
    
    print(f"Starting training for {args.max_steps} iterations...")
    Path(args.output_dir).mkdir(parents=True, exist_ok=True)
    
    with mlflow.start_run(run_name=args.mlflow_run_name or None):
        mlflow.log_params(vars(args))
        train(
            model=model,
            optimizer=opt,
            train_dataset=CacheDataset(train_set),
            val_dataset=CacheDataset(valid_set),
            args=training_args,
            training_callback=MLflowCallback()
        )

    print(f"Training complete. Adapters saved to {args.output_dir}")

if __name__ == "__main__":
    main()
