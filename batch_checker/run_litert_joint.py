"""Runs one joint-benchmark prompt through the iOS LiteRT-LM Gemma 4 E4B model.

Requests match `ios/Sources/Shared/MediaPipeGrammarChecker.swift`: one user
message of `prompt + "\\n\\nAnalyze this text:\\n" + text`, greedy decoding,
no thinking, CPU backend, 1,024 total tokens. Output rows (`id`, `raw`,
`error`) feed `benchmark_joint.py combine`.

    uv run --with litert-lm python batch_checker/run_litert_joint.py \\
      batch_checker/prompts/e4b_corrections.txt EXAMPLES.jsonl OUTPUT.jsonl
"""

import argparse
import json
import time
from pathlib import Path

import litert_lm

DEFAULT_MODEL = Path("models/litert/gemma-4-E4B-it.litertlm")


def response_text(message) -> str:
    return "".join(
        part.get("text", "")
        for part in message.get("content", [])
        if part.get("type") == "text"
    ).strip()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prompt_file", type=Path)
    parser.add_argument("examples", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--model", type=Path, default=DEFAULT_MODEL)
    parser.add_argument("--limit", type=int, default=0)
    args = parser.parse_args()

    system = args.prompt_file.read_text(encoding="utf-8").strip()
    examples = [json.loads(line) for line in args.examples.open(encoding="utf-8")]
    if args.limit:
        examples = examples[: args.limit]
    done = set()
    if args.output.exists():
        done = {json.loads(line)["id"] for line in args.output.open(encoding="utf-8")}

    engine = litert_lm.Engine(
        str(args.model),
        backend=litert_lm.Backend.CPU(),
        max_num_tokens=1024,
        cache_dir=str(Path.home() / "Library/Caches/litert-joint"),
    )
    sampler = litert_lm.SamplerConfig(top_k=1, top_p=1.0, temperature=0.0, seed=7)
    thinking = litert_lm.ThinkingConfig(enable_thinking=False)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    started = time.time()
    with args.output.open("a", encoding="utf-8") as handle:
        for index, example in enumerate(examples, 1):
            if example["id"] in done:
                continue
            prompt = f"{system}\n\nAnalyze this text:\n{example['source']}"
            row = {"id": example["id"], "raw": "", "error": None}
            try:
                conversation = engine.create_conversation(
                    sampler_config=sampler, thinking_config=thinking
                )
                row["raw"] = response_text(conversation.send_message(prompt))
                conversation.close()
            except Exception as error:  # recorded and scored as an empty result
                row["error"] = f"{type(error).__name__}: {error}"
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
            handle.flush()
            if index % 25 == 0:
                rate = (time.time() - started) / index
                print(f"{index}/{len(examples)} {rate:.1f}s/example", flush=True)
    engine.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
