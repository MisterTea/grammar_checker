"""Builds the style-tone benchmark from openly licensed, human-rated data.

- politeness: Stanford Politeness Corpus requests (Wikipedia and Stack
  Exchange; five annotators each). Normalized score <= -1.2 needs a tone
  suggestion; >= +1.0 does not.
- formality: Pavlick & Tetreault (2016) sentence formality ratings (-3..3).
  Score <= -1.5 needs a suggestion; >= +1.2 does not (news excluded on
  both sides). Both
  sides need at least six words, so fragments like "Yup." are left out.

Each type gets 400 positives and 400 negatives, split evenly into
``dev.jsonl`` (for prompt work) and ``test.jsonl``. Raw inputs are read from
``datasets/raw-style`` (see the README for download commands).

    uv run python batch_checker/build_tone_benchmark.py
"""

import csv
import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RAW = ROOT / "datasets" / "raw-style"
OUTPUT = ROOT / "datasets" / "style-benchmarks" / "style-tone"
PER_SIDE = 400


def example(dataset: str, key: str, text: str, needs_edit: bool, provenance: str) -> dict:
    return {
        "id": f"{dataset}-{key}",
        "dataset": dataset,
        "source": " ".join(text.split()),
        "references": [],
        "expected_intent": "style" if needs_edit else "none",
        "should_suggest": needs_edit,
        "provenance": provenance,
    }


def politeness() -> tuple[list[dict], list[dict]]:
    positives, negatives = [], []
    for corpus in ("wikipedia", "stack-exchange"):
        path = RAW / f"{corpus}-politeness-corpus" / "utterances.jsonl"
        for line in path.open(encoding="utf-8"):
            row = json.loads(line)
            score = row["meta"]["Normalized Score"]
            if "<url>" in row["text"] or len(row["text"].split()) < 6:
                continue
            provenance = f"Stanford Politeness Corpus ({corpus}), normalized score {score:.2f}"
            if score <= -1.2:
                positives.append(example("politeness", f"{corpus}-{row['id']}", row["text"], True, provenance))
            elif score >= 1.0:
                negatives.append(example("politeness", f"{corpus}-{row['id']}", row["text"], False, provenance))
    return positives, negatives


def formality() -> tuple[list[dict], list[dict]]:
    positives, negatives = [], []
    for split in ("train", "test"):
        with (RAW / f"pavlick-{split}.csv").open(encoding="utf-8") as handle:
            for index, row in enumerate(csv.DictReader(handle)):
                score, text = float(row["avg_score"]), row["sentence"]
                if len(text.split()) < 6:
                    continue
                key = f"{row['domain']}-{split}-{index}"
                provenance = f"Pavlick & Tetreault 2016 ({row['domain']}), formality {score:+.2f}"
                if score <= -1.5 and row["domain"] != "news":
                    positives.append(example("formality", key, text, True, provenance))
                elif score >= 1.2 and row["domain"] != "news":
                    negatives.append(example("formality", key, text, False, provenance))
    return positives, negatives


def main() -> int:
    rng = random.Random(0)
    dev, test = [], []
    for positives, negatives in (politeness(), formality()):
        for side in (positives, negatives):
            rng.shuffle(side)
            chosen = side[:PER_SIDE]
            dev += chosen[: PER_SIDE // 2]
            test += chosen[PER_SIDE // 2 :]
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for name, rows in (("dev", dev), ("test", test), ("examples", dev + test)):
        with (OUTPUT / f"{name}.jsonl").open("w", encoding="utf-8") as handle:
            for row in rows:
                handle.write(json.dumps(row, ensure_ascii=False) + "\n")
        print(f"{name}: {len(rows)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
