#!/usr/bin/env python3
"""Build provenance-tracked grammar data with realistic synthetic errors.

The input manifest is JSON:
{
  "sources": [
    {"name":"clean-corpus","path":"clean.txt","format":"text",
     "license":"CC-BY-4.0","commercial_use":true},
    {"name":"human-gec","path":"pairs.tsv","format":"tsv",
     "license":"...", "commercial_use":false}
  ]
}

Text sources are synthetically corrupted. TSV sources contain source and
corrected target in the first two columns. Splits are assigned from the clean
document before any variants are generated, preventing source leakage.
"""

from __future__ import annotations

import argparse
import csv
from dataclasses import asdict, dataclass
from difflib import SequenceMatcher
import hashlib
import json
from pathlib import Path
import random
import re
from typing import Callable, Iterable


@dataclass(frozen=True)
class CorpusSource:
    name: str
    path: str
    format: str
    license: str
    commercial_use: bool
    text_field: str = "text"


@dataclass(frozen=True)
class SyntheticRule:
    name: str
    category: str
    corrupt: Callable[[str], str | None]


# Kept as explicit functions so every corruption is inspectable and unit
# testable; no teacher model silently changes meaning.
def singular_agreement(text: str) -> str | None:
    replacements = {"is": "are", "was": "were", "has": "have", "does": "do"}
    match = re.search(r"\b(He|She|It) (is|was|has|does)\b", text)
    if not match:
        return None
    verb_start, verb_end = match.span(2)
    return text[:verb_start] + replacements[match.group(2)] + text[verb_end:]


def plural_agreement(text: str) -> str | None:
    replacements = {"are": "is", "were": "was", "have": "has", "do": "does"}
    match = re.search(r"\b(They|We) (are|were|have|do)\b", text)
    if not match:
        return None
    verb_start, verb_end = match.span(2)
    return text[:verb_start] + replacements[match.group(2)] + text[verb_end:]


def remove_article(text: str) -> str | None:
    match = re.search(r"(?<=\s)(?:a|an|the)\s+", text, flags=re.IGNORECASE)
    return text[: match.start()] + text[match.end() :] if match else None


def remove_contraction_apostrophe(text: str) -> str | None:
    match = re.search(
        r"\b(?:don't|doesn't|didn't|can't|won't|isn't|aren't|it's|we're|they're)\b",
        text,
        flags=re.IGNORECASE,
    )
    if not match:
        return None
    value = match.group().replace("'", "")
    return text[: match.start()] + value + text[match.end() :]


def remove_question_mark(text: str) -> str | None:
    stripped = text.rstrip()
    if not stripped.endswith("?"):
        return None
    index = text.rfind("?")
    return text[:index] + text[index + 1 :]


def comma_splice(text: str) -> str | None:
    match = re.search(r"\. ([A-Z][a-z]+)\b", text)
    if not match:
        return None
    next_word = match.group(1)
    return (
        text[: match.start()]
        + ", "
        + next_word[0].lower()
        + next_word[1:]
        + text[match.end() :]
    )


def lowercase_sentence_start(text: str) -> str | None:
    match = re.search(r"[A-Z]", text)
    if not match:
        return None
    return text[: match.start()] + match.group().lower() + text[match.end() :]


def remove_introductory_comma(text: str) -> str | None:
    match = re.match(
        r"(However|Therefore|Instead|Meanwhile|Consequently),",
        text,
        flags=re.IGNORECASE,
    )
    if not match:
        return None
    return text[: match.end() - 1] + text[match.end() :]


def wrong_participle(text: str) -> str | None:
    replacements = {
        "has gone": "has went",
        "have gone": "have went",
        "has written": "has wrote",
        "have written": "have wrote",
        "has seen": "has saw",
        "have seen": "have saw",
    }
    for correct, incorrect in replacements.items():
        match = re.search(rf"\b{re.escape(correct)}\b", text, re.IGNORECASE)
        if match:
            return text[: match.start()] + incorrect + text[match.end() :]
    return None


SYNTHETIC_RULES = (
    SyntheticRule("singular-subject-agreement", "grammar", singular_agreement),
    SyntheticRule("plural-subject-agreement", "grammar", plural_agreement),
    SyntheticRule("missing-article", "grammar", remove_article),
    SyntheticRule("missing-apostrophe", "punctuation", remove_contraction_apostrophe),
    SyntheticRule("missing-question-mark", "punctuation", remove_question_mark),
    SyntheticRule("comma-splice", "punctuation", comma_splice),
    SyntheticRule("sentence-capitalization", "punctuation", lowercase_sentence_start),
    SyntheticRule("introductory-comma", "punctuation", remove_introductory_comma),
    SyntheticRule("irregular-participle", "grammar", wrong_participle),
)


def stable_split(clean_text: str, seed: int) -> str:
    digest = hashlib.sha256(f"{seed}\0{clean_text}".encode()).digest()
    bucket = int.from_bytes(digest[:8], "big") % 100
    if bucket < 10:
        return "test"
    if bucket < 20:
        return "validation"
    return "train"


def source_hash(clean_text: str) -> str:
    return hashlib.sha256(clean_text.encode()).hexdigest()


def character_edits(source: str, target: str) -> list[dict[str, object]]:
    edits = []
    for operation, i1, i2, j1, j2 in SequenceMatcher(
        None, source, target
    ).get_opcodes():
        if operation == "equal":
            continue
        edits.append(
            {
                "start": i1,
                "length": i2 - i1,
                "source": source[i1:i2],
                "replacement": target[j1:j2],
            }
        )
    return edits


def iter_source_rows(source: CorpusSource, root: Path) -> Iterable[tuple[str, str]]:
    path = (root / source.path).resolve()
    if source.format == "text":
        for line in path.read_text(encoding="utf-8").splitlines():
            text = line.strip()
            if text:
                yield text, text
        return
    if source.format == "jsonl":
        with path.open(encoding="utf-8") as handle:
            for line in handle:
                row = json.loads(line)
                text = str(row.get(source.text_field, "")).strip()
                if text:
                    yield text, text
        return
    if source.format == "tsv":
        with path.open(encoding="utf-8") as handle:
            for row in csv.reader(handle, delimiter="\t"):
                if len(row) >= 2 and row[0].strip() and row[1].strip():
                    yield row[0].strip(), row[1].strip()
        return
    raise ValueError(f"Unsupported format {source.format!r} for {source.name}")


def build(
    manifest_path: Path,
    output_dir: Path,
    seed: int,
    identity_ratio: float,
    variants_per_text: int,
    allow_research_only: bool,
) -> dict[str, object]:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    sources = [CorpusSource(**row) for row in manifest["sources"]]
    restricted = [source.name for source in sources if not source.commercial_use]
    if restricted and not allow_research_only:
        raise ValueError(
            "Research-only sources require --allow-research-only: "
            + ", ".join(restricted)
        )

    output_dir.mkdir(parents=True, exist_ok=True)
    paths = {
        split: output_dir / f"{split}.jsonl"
        for split in ("train", "validation", "test")
    }
    handles = {split: path.open("w", encoding="utf-8") for split, path in paths.items()}
    counts = {split: 0 for split in paths}
    rng = random.Random(seed)
    seen: set[tuple[str, str]] = set()
    try:
        for corpus in sources:
            for source_text, target_text in iter_source_rows(
                corpus, manifest_path.parent
            ):
                clean = target_text
                split = stable_split(clean, seed)
                doc_hash = source_hash(clean)
                candidates: list[tuple[str, str, str]] = []
                if source_text != target_text:
                    candidates.append((source_text, "human", "mixed"))
                else:
                    applicable = []
                    for rule in SYNTHETIC_RULES:
                        corrupted = rule.corrupt(clean)
                        if corrupted and corrupted != clean:
                            applicable.append(
                                (corrupted, rule.name, rule.category)
                            )
                    rng.shuffle(applicable)
                    candidates.extend(applicable[:variants_per_text])
                    if rng.random() < identity_ratio:
                        candidates.append((clean, "identity", "none"))

                for corrupted, rule_name, category in candidates:
                    key = (corrupted, clean)
                    if key in seen:
                        continue
                    seen.add(key)
                    row = {
                        "source": corrupted,
                        "target": clean,
                        "edits": character_edits(corrupted, clean),
                        "category": category,
                        "synthetic_rule": rule_name,
                        "provenance": corpus.name,
                        "license": corpus.license,
                        "commercial_use": corpus.commercial_use,
                        "source_document_sha256": doc_hash,
                        "split": split,
                    }
                    handles[split].write(
                        json.dumps(row, ensure_ascii=False) + "\n"
                    )
                    counts[split] += 1
    finally:
        for handle in handles.values():
            handle.close()

    output_manifest = {
        "seed": seed,
        "identity_ratio": identity_ratio,
        "variants_per_text": variants_per_text,
        "sources": [asdict(source) for source in sources],
        "rules": [
            {"name": rule.name, "category": rule.category}
            for rule in SYNTHETIC_RULES
        ],
        "counts": counts,
        "research_only_included": bool(restricted),
    }
    (output_dir / "manifest.json").write_text(
        json.dumps(output_manifest, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return output_manifest


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--identity-ratio", type=float, default=0.5)
    parser.add_argument("--variants-per-text", type=int, default=2)
    parser.add_argument("--allow-research-only", action="store_true")
    args = parser.parse_args()
    if not 0 <= args.identity_ratio <= 1:
        parser.error("--identity-ratio must be between 0 and 1")
    if args.variants_per_text < 1:
        parser.error("--variants-per-text must be positive")
    report = build(
        args.manifest,
        args.output_dir,
        args.seed,
        args.identity_ratio,
        args.variants_per_text,
        args.allow_research_only,
    )
    print(json.dumps(report, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
