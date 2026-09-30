"""Offline test of a verifier call on saved style edits.

For every style edit the style call proposed (before the confidence and
material filters), asks the model with ``prompts/style_verifier.txt`` whether
the revised sentence is clearly better. Writes ``OUTPUT/style.jsonl`` with
each edit's confidence replaced by the verifier's P(yes), taken from token
log-probabilities, so ``tune_style_gate.py`` can grid thresholds on it.

    uv run python batch_checker/verify_style.py runs/style-search/examples.jsonl \\
      runs/style-search/base runs/style-search/base-verified \\
      --corrections runs/style-search/base/corrections.jsonl
"""

import argparse
import json
import math
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import benchmark_style
from benchmark_style import (
    CORRECTION_CATEGORIES,
    STYLE_CATEGORIES,
    accepted_edits,
    parse_json_response,
    read_examples,
    read_jsonl,
)
from run_platform_joint import post

PROMPT = Path(__file__).parent / "prompts" / "style_verifier.txt"


def candidate_edits(corrections_raw: str, style_raw: str, text: str) -> list[dict]:
    """Style edits the apps could show, ignoring confidence and material gates."""
    try:
        corrections = parse_json_response(corrections_raw)
    except (json.JSONDecodeError, ValueError):
        corrections = {"edits": []}
    try:
        style = parse_json_response(style_raw)
    except (json.JSONDecodeError, ValueError):
        return []
    raw_edits = [
        {**edit, "confidence": 1.0}
        for edit in style["edits"]
        if isinstance(edit, dict)
    ]
    original = benchmark_style.material_style_edit
    benchmark_style.material_style_edit = lambda *_: True
    try:
        fixed = accepted_edits(corrections, text, CORRECTION_CATEGORIES)
        edits = accepted_edits({"edits": raw_edits}, text, STYLE_CATEGORIES, fixed)
    finally:
        benchmark_style.material_style_edit = original
    fixed_ids = {id(edit) for edit in fixed}
    kept = []
    for edit in edits:
        if id(edit) in fixed_ids or edit.category != "style":
            continue
        raw = next(
            item for item in style["edits"]
            if isinstance(item, dict) and str(item.get("source")) == edit.source
        )
        revised = text[: edit.python_start] + edit.replacement + text[edit.python_end :]
        kept.append({"raw": raw, "revised": revised})
    return kept


def hash_order(text: str) -> bool:
    return zlib.crc32(text.encode("utf-8")) % 2 == 0


def p_yes(response: dict) -> float:
    choice = response["choices"][0]
    for position in (choice.get("logprobs") or {}).get("content") or []:
        token = position["token"].strip().strip('"').casefold()
        if token.startswith(("yes", "no")):
            yes = no = 0.0
            for alternative in position.get("top_logprobs", []):
                name = alternative["token"].strip().strip('"').casefold()
                if name.startswith("yes"):
                    yes += math.exp(alternative["logprob"])
                elif name.startswith("no"):
                    no += math.exp(alternative["logprob"])
            if yes + no:
                return yes / (yes + no)
            return float(token.startswith("yes"))
    content = choice["message"]["content"]
    return float('"yes"' in content)


def p_choice(response: dict, wanted: str) -> float:
    """P(`wanted`) between the A and B answers of the pairwise prompt."""
    choice = response["choices"][0]
    for position in (choice.get("logprobs") or {}).get("content") or []:
        token = position["token"].strip().strip('"')
        if token in {"A", "B"}:
            weights = {"A": 0.0, "B": 0.0}
            for alternative in position.get("top_logprobs", []):
                name = alternative["token"].strip().strip('"')
                if name in weights:
                    weights[name] += math.exp(alternative["logprob"])
            total = weights["A"] + weights["B"]
            return weights[wanted] / total if total else float(token == wanted)
    return float(f'"{wanted}"' in choice["message"]["content"])


def verify(host: str, system: str, original: str, revised: str, pairwise: bool = False) -> float:
    if pairwise:
        # Deterministic order swap so position bias cannot favor the edit.
        revised_first = hash_order(original)
        first, second = (revised, original) if revised_first else (original, revised)
        user = f"A: {first}\nB: {second}"
    else:
        user = f"Original: {original}\nRevised: {revised}"
    for attempt in range(8):
        try:
            response = post(f"{host}/v1/chat/completions", {
                "messages": [
                    {"role": "system", "content": system},
                    {"role": "user", "content": user},
                ],
                "temperature": 0,
                "max_tokens": 32,
                "chat_template_kwargs": {"enable_thinking": False},
                "response_format": {"type": "json_object"},
                "logprobs": True,
                "top_logprobs": 10,
            })
            if pairwise:
                return p_choice(response, "A" if revised_first else "B")
            return p_yes(response)
        except Exception:
            if attempt == 7:
                raise
    raise AssertionError("unreachable")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("examples", type=Path)
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--corrections", type=Path)
    parser.add_argument("--prompt", type=Path, default=PROMPT)
    parser.add_argument("--host", default="http://127.0.0.1:8002")
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument(
        "--pairwise", action="store_true",
        help="Ask which of the two versions is better, in hashed order.",
    )
    args = parser.parse_args()

    system = args.prompt.read_text(encoding="utf-8").strip()
    examples = {example.id: example for example in read_examples(args.examples)}
    corrections = {
        row["id"]: row
        for row in read_jsonl(args.corrections or args.run_dir / "corrections.jsonl")
    }
    style = [row for row in read_jsonl(args.run_dir / "style.jsonl") if row["id"] in examples]

    def run(row: dict) -> dict:
        text = examples[row["id"]].source
        edits = []
        for candidate in candidate_edits(corrections[row["id"]]["raw"], row["raw"], text):
            probability = verify(args.host, system, text, candidate["revised"], args.pairwise)
            edits.append({**candidate["raw"], "confidence": probability, "style_confidence": candidate["raw"].get("confidence")})
        return {"id": row["id"], "raw": json.dumps({"edits": edits}), "error": row.get("error")}

    args.output_dir.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(args.workers) as pool:
        rows = list(pool.map(run, style))
    with (args.output_dir / "style.jsonl").open("w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    verified = sum(len(json.loads(row["raw"])["edits"]) for row in rows)
    print(f"verified {verified} style edits over {len(rows)} examples")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
