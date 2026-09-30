#!/usr/bin/env python3
"""Evaluate MLX models on grammar correction using LanguageTool as a judge."""

import argparse
import json
import csv
import os
import shutil
from pathlib import Path
from tqdm import tqdm
from mlx_lm import load, generate
import language_tool_python

SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes to the text to correct any grammar and spelling errors.
The text may be incomplete, so please refrain from making any changes beyond the end of the text.
Do not put a period at the end of the corrected text."""

PROMPT_FOOTER = "\n\nCorrected text:"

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

def build_prompt(tokenizer, source: str) -> str:
    messages = [
        {"role": "system", "content": SYSTEM_PROMPT},
        {"role": "user", "content": f"Original text:\n{source}{PROMPT_FOOTER}"},
    ]
    if hasattr(tokenizer, "apply_chat_template"):
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        # Manually append the end-of-thought marker to skip the thinking block
        return prompt + "<channel|>"
    return f"{SYSTEM_PROMPT}\n\nOriginal text:\n{source}{PROMPT_FOOTER}<channel|>"

def strip_thought(text: str) -> str:
    if "<|channel>thought" in text:
        if "==========\n" in text:
            parts = text.split("==========\n")
            if len(parts) > 1:
                text = parts[-1].strip()
    text = text.replace("<channel|>", "").strip()
    return text

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--dataset", default="datasets/C4_200M.tsv-00000-of-00010")
    parser.add_argument("--limit", type=int, default=50)
    parser.add_argument("--max-tokens", type=int, default=512)
    args = parser.parse_args()

    ensure_java_available()
    tool = language_tool_python.LanguageTool("en-US")

    print(f"Loading model {args.model}...")
    model, tokenizer = load(args.model)

    passed_lt = 0
    passed_em = 0
    failed_lt = 0
    skipped_lt = 0
    total = 0

    with open(args.dataset, "r", encoding="utf-8") as f:
        reader = csv.reader(f, delimiter="\t")
        for i, row in enumerate(tqdm(reader, total=args.limit)):
            if i >= args.limit:
                break
            if len(row) < 2:
                continue
            
            source, expected = row[0], row[1]
            expected_clean = expected.strip()
            prompt = build_prompt(tokenizer, source)
            
            response = generate(model, tokenizer, prompt=prompt, max_tokens=args.max_tokens, verbose=False)
            actual = strip_thought(response)
            
            if not actual:
                failed_lt += 1
            else:
                # Exact Match
                if actual == expected_clean:
                    passed_em += 1

                # LanguageTool
                before_matches = tool.check(source)
                after_matches = tool.check(actual)
                
                if not before_matches:
                    skipped_lt += 1
                elif not after_matches:
                    passed_lt += 1
                else:
                    failed_lt += 1
            total += 1

    print(f"\nModel: {args.model}")
    print(f"Total: {total}")
    print(f"Exact Match: {passed_em} ({passed_em/total:.2%})")
    print(f"Passed (LT Clean): {passed_lt}")
    print(f"Failed (LT Issues): {failed_lt}")
    print(f"Skipped (Source Clean): {skipped_lt}")
    if (passed_lt + failed_lt) > 0:
        print(f"LT Accuracy (on valid cases): {passed_lt/(passed_lt+failed_lt):.2%}")

if __name__ == "__main__":
    main()
