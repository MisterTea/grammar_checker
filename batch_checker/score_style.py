"""Asks Gemma to rate each sentence 1-5 on several writing qualities.

Each rating is read as an expected value over the digit tokens' log
probabilities, so thresholds can be finer than whole points. Writes
``OUTPUT`` rows of ``{id, scores, raw}``; ``tune_score_gate.py`` picks
thresholds.

    uv run python batch_checker/score_style.py runs/style-search/examples.jsonl \\
      runs/style-search/scores.jsonl
"""

import argparse
import json
import math
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from benchmark_style import read_examples
from run_platform_joint import post

PROMPT = Path(__file__).parent / "prompts" / "style_scores.txt"
DIGITS = {str(value): value for value in range(1, 6)}


def expected_scores(response: dict) -> dict[str, float]:
    choice = response["choices"][0]
    content = choice["message"]["content"]
    keys = list(json.loads(content[content.index("{"): content.rindex("}") + 1]))
    positions = [
        position for position in choice["logprobs"]["content"]
        if position["token"].strip() in DIGITS
    ]
    scores = {}
    for key, position in zip(keys, positions):
        weights = {
            DIGITS[alternative["token"].strip()]: math.exp(alternative["logprob"])
            for alternative in position["top_logprobs"]
            if alternative["token"].strip() in DIGITS
        }
        total = sum(weights.values())
        scores[key] = (
            sum(value * weight for value, weight in weights.items()) / total
            if total else float(DIGITS[position["token"].strip()])
        )
    return scores


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--prompt", type=Path, default=PROMPT)
    parser.add_argument("--host", default="http://127.0.0.1:8002")
    parser.add_argument("--workers", type=int, default=8)
    args = parser.parse_args()

    system = args.prompt.read_text(encoding="utf-8").strip()
    examples = read_examples(args.examples)

    def run(example) -> dict:
        row = {"id": example.id, "scores": {}, "raw": "", "error": None}
        for attempt in range(8):
            try:
                response = post(f"{args.host}/v1/chat/completions", {
                    "messages": [
                        {"role": "system", "content": system},
                        {"role": "user", "content": f"Rate this text:\n{example.source}"},
                    ],
                    "temperature": 0,
                    "max_tokens": 96,
                    "chat_template_kwargs": {"enable_thinking": False},
                    "response_format": {"type": "json_object"},
                    "logprobs": True,
                    "top_logprobs": 10,
                })
                row["raw"] = response["choices"][0]["message"]["content"]
                row["scores"] = expected_scores(response)
                row["error"] = None
                break
            except Exception as error:
                row["error"] = f"{type(error).__name__}: {error}"
        return row

    with ThreadPoolExecutor(args.workers) as pool:
        rows = list(pool.map(run, examples))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    print(f"scored {sum(not row['error'] for row in rows)}/{len(rows)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
