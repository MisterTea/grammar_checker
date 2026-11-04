"""Measures how far prompting alone takes Gemma on CWEB-G.

Each variant turns a source sentence into a corrected sentence, either from
the apps' structured span edits or from a direct minimal-edit rewrite.
``--samples N`` draws N sampled outputs and scores keeping only token edits
proposed by at least k of them, for every k (edit-level majority voting).
Outputs are cached per variant, so rescoring is free. Tune on the dev split;
score the test split once.

    uv run python batch_checker/cweb_prompt_search.py rewrite-minimal \\
      --split dev --limit 600 --host http://127.0.0.1:8002
"""

from __future__ import annotations

import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import difflib
import functools
import json
import math
from pathlib import Path
import random
import re
import sys
import time

sys.path.insert(0, str(Path(__file__).parent))

from benchmark_gec import (  # noqa: E402
    Benchmark,
    extract_member,
    m2_sources,
    write_lines,
)
from benchmark_style import (  # noqa: E402
    accepted_edits,
    apply_edits,
    parse_json_response,
    request_json,
)

ROOT = Path(__file__).resolve().parents[1]
PROMPTS = Path(__file__).parent / "prompts"
ARCHIVE = ROOT / "datasets/benchmarks/downloads/cweb.tar.gz"

REWRITE_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes needed to correct grammar, spelling, and punctuation.
Preserve the original meaning and formatting."""

REWRITE_MINIMAL_PROMPT = """You proofread web text. Return the text with only clear errors fixed, and nothing else.
Fix misspellings, wrong word forms, subject-verb agreement, wrong or missing articles and prepositions, missing apostrophes, and punctuation that is plainly wrong.
Do not rephrase, reorder, shorten, or improve style. Do not change capitalization of headings or names, informal wording, sentence fragments, lists, or optional commas. Most text is already correct; if it has no clear error, return it exactly as given.

Text: Click here to learn more about our services
Click here to learn more about our services
Text: She have been working here since 2010 .
She has been working here since 2010 .
Text: Best Hotels in Paris - Book Now
Best Hotels in Paris - Book Now
Text: The team recieved alot of feedback from it's users.
The team received a lot of feedback from its users.
Text: We offer a wide range of products, including shoes, bags and accessories.
We offer a wide range of products, including shoes, bags and accessories."""


def pass_prompt(name: str) -> str:
    return (PROMPTS / f"e2b_{name}.txt").read_text(encoding="utf-8").strip()


# Each structured pass: (prompt name, reasons, max_tokens).
STRUCTURED = {
    "app": [("spelling", False, 160), ("grammar", True, 1024), ("punctuation", False, 160)],
    "app-noreason": [("spelling", False, 160), ("grammar", False, 160), ("punctuation", False, 160)],
}
REWRITE_CAREFUL_PROMPT = """You proofread web text. Return the text with only clear errors fixed, and nothing else.
Fix misspellings, wrong word forms, subject-verb agreement, wrong verb tense, wrong or missing articles and prepositions, and missing apostrophes.
Keep everything else exactly as written: capitalization (titles, product names, and capitalized words stay capitalized), quotation marks, brackets, dashes, hyphens, numbers, and commas. Do not add or remove commas. Do not rephrase, reorder, shorten, or improve style. Informal wording, fragments, headings, and lists are fine. Most text is already correct; if it has no clear error, return it exactly as given.

Text: Click here to learn more about our Services
Click here to learn more about our Services
Text: She have been working here since 2010.
She has been working here since 2010.
Text: Best Hotels in Paris - Book Now
Best Hotels in Paris - Book Now
Text: The team recieved alot of feedback from it's users.
The team received a lot of feedback from its users.
Text: He told 'The Times' [the deal] was finished, and we agreed.
He told 'The Times' [the deal] was finished, and we agreed.
Text: Their are many reason to visit the city
There are many reasons to visit the city
Text: We offer a wide range of products including shoes, bags and accessories.
We offer a wide range of products including shoes, bags and accessories."""

def m2_edits(block: str, annotator: int = 0) -> list[tuple[int, int, list[str]]]:
    edits = []
    for line in block.splitlines()[1:]:
        span, kind, replacement, *_, coder = line[2:].split("|||")
        if kind != "noop" and int(coder) == annotator:
            start, end = map(int, span.split())
            edits.append((start, end, replacement.split()))
    return sorted(edits)


def corrected_m2(block: str, annotator: int = 0, first_only: bool = False) -> tuple[str, bool]:
    tokens_ = block.splitlines()[0][2:].split()
    edits = m2_edits(block, annotator)
    for start, end, replacement in sorted(edits[:1] if first_only else edits, reverse=True):
        tokens_[start:end] = replacement
    return " ".join(tokens_), bool(edits)


def dev_one_fix_shots(count: int = 4, skip: int = 1000) -> str:
    """Clean, single-error, and multi-error (first fix only) pairs from CWEB-G
    dev sentences past the scored prefix."""
    from benchmark_gec import m2_blocks

    clean, single, multiple = [], [], []
    for block in m2_blocks(ROOT / "datasets/benchmarks/cweb-g-dev/gold.m2")[skip:]:
        source = block.splitlines()[0][2:]
        if not 8 <= len(source.split()) <= 25:
            continue
        edits = m2_edits(block)
        untouched = all("|||noop|||" in line for line in block.splitlines()[1:])
        if untouched and len(clean) < count:
            clean.append((source, source))
        elif len(edits) == 1 and len(single) < count:
            single.append((source, corrected_m2(block)[0]))
        elif len(edits) >= 2 and not multiple:
            multiple.append((source, corrected_m2(block, first_only=True)[0]))
        if len(clean) == count and len(single) == count and multiple:
            break
    pairs = [pair for both in zip(clean, single) for pair in both] + multiple
    return "\n".join(f"Text: {detokenize(source)}\n{detokenize(target)}" for source, target in pairs)


ONE_FIX_INSTRUCTIONS = """You proofread web text one error at a time. Find the first clear error, fix only that error, and return the full text with that single change and nothing else.
Clear errors are misspellings, wrong word forms, subject-verb agreement, wrong verb tense, wrong or missing articles and prepositions, missing apostrophes, and plainly wrong punctuation.
Keep everything else exactly as written, including capitalization, quotation marks, brackets, dashes, and numbers. Do not rephrase, reorder, shorten, or improve style. Informal wording, fragments, headings, and lists are fine. Most text is already correct; if it has no clear error, return it exactly as given."""


@functools.cache
def one_fix_prompt() -> str:
    return f"{ONE_FIX_INSTRUCTIONS}\n\n{dev_one_fix_shots()}"


JUDGE_PROMPT = """You compare two versions of the same web text. Decide which version has better spelling, grammar, and punctuation. Ignore style and wording preferences. If both are equally correct, answer Same."""


def judge(host: str, original: str, revised: str) -> float:
    """Probability that `revised` is better than `original`, averaged over
    both presentation orders to cancel position bias."""
    scores = []
    for first, second, revised_label in ((original, revised, "B"), (revised, original, "A")):
        body = {
            "messages": [
                {"role": "system", "content": JUDGE_PROMPT},
                {"role": "user", "content": f"A: {first}\nB: {second}\nWhich is better? Answer A, B, or Same."},
            ],
            "temperature": 0,
            "max_tokens": 1,
            "logprobs": True,
            "top_logprobs": 10,
            "chat_template_kwargs": {"enable_thinking": False},
        }
        top = request_json(f"{host}/v1/chat/completions", body)["choices"][0]["logprobs"]["content"][0]["top_logprobs"]
        mass = {"A": 0.0, "B": 0.0, "SAME": 0.0}
        for item in top:
            label = item["token"].strip().upper()
            if label in mass:
                mass[label] += math.exp(item["logprob"])
        total = sum(mass.values())
        scores.append(mass[revised_label] / total if total else 0.0)
    return sum(scores) / len(scores)


SELF_CHECK_RULE = """Reply in exactly two lines. First "Rewritten:" and the text with clear errors fixed. Then "Better:" and Yes or No: Yes only if the rewritten text fixes a clear error in the original; No if it is unchanged or the changes are only style, preference, capitalization, or optional punctuation."""

# Rewrites that are not improvements, so the model learns to answer No.
SELF_CHECK_NEGATIVES = [
    ("Best Hotels in Paris - Book Now", "Best hotels in Paris: book now."),
    ("We offer a wide range of products including shoes, bags and accessories.",
     "We offer a wide range of products, including shoes, bags, and accessories."),
]


@functools.cache
def self_check_prompt() -> str:
    instructions = REWRITE_CAREFUL_PROMPT.split("\n\n")[0].replace(" Do not add or remove commas.", "")
    examples = []
    for block in dev_shots().split("\nText: "):
        source, target = block.removeprefix("Text: ").split("\n", 1)
        examples.append(f"Text: {source}\nRewritten: {target}\nBetter: {'No' if source == target else 'Yes'}")
    for index, (source, target) in enumerate(SELF_CHECK_NEGATIVES):
        examples.insert(2 + 5 * index, f"Text: {source}\nRewritten: {target}\nBetter: No")
    return f"{instructions}\n{SELF_CHECK_RULE}\n\n" + "\n".join(examples)


def yes_probability(top: list[dict]) -> float:
    yes = sum(math.exp(item["logprob"]) for item in top if item["token"].strip().lower() == "yes")
    no = sum(math.exp(item["logprob"]) for item in top if item["token"].strip().lower() == "no")
    return yes / (yes + no) if yes + no else 0.0


def self_check(host: str, text: str) -> dict:
    """One request: the rewrite, then the model's own verdict on it."""
    body = {
        "messages": [
            {"role": "system", "content": self_check_prompt()},
            {"role": "user", "content": f"Text: {text}"},
        ],
        "temperature": 0,
        "max_tokens": 320,
        "logprobs": True,
        "top_logprobs": 10,
        "chat_template_kwargs": {"enable_thinking": False},
    }
    choice = request_json(f"{host}/v1/chat/completions", body)["choices"][0]
    content = choice["message"].get("content") or ""
    match = re.search(r"Rewritten:\s*(.*)", content)
    rewritten = match.group(1).strip() if match else ""
    if not rewritten or difflib.SequenceMatcher(None, rewritten, text).ratio() < 0.6:
        return {"text": text, "p": 0.0}
    # The verdict is the first yes/no token after "Better:".
    seen = ""
    for item in (choice.get("logprobs") or {}).get("content", []):
        if "Better:" in seen and item["token"].strip().lower() in ("yes", "no"):
            return {"text": rewritten, "p": yes_probability(item["top_logprobs"])}
        seen += item["token"]
    return {"text": rewritten, "p": 0.0}


def follow_up(host: str, variant: str, text: str, rewritten: str, reasons: bool = False) -> float:
    """Same conversation: after the rewrite, ask whether it is better."""
    body = {
        "messages": [
            {"role": "system", "content": rewrite_prompt(variant)},
            {"role": "user", "content": f"Text: {text}"},
            {"role": "assistant", "content": rewritten},
            {
                "role": "user",
                "content": "Is your rewritten text actually better than the original? Answer Yes only if it "
                "fixes a clear error; No if the changes are only style, preference, capitalization, or "
                "optional punctuation. Answer Yes or No.",
            },
        ],
        "temperature": 0,
        "max_tokens": 1024 if reasons else 1,
        "logprobs": True,
        "top_logprobs": 10,
        "chat_template_kwargs": {"enable_thinking": reasons},
    }
    choice = request_json(f"{host}/v1/chat/completions", body)["choices"][0]
    tokens_ = choice["logprobs"]["content"]
    if reasons:
        # The answer follows the end of the reasoning channel.
        ends = [index for index, item in enumerate(tokens_) if item["token"] == "<channel|>"]
        answers = [
            item for item in tokens_[ends[-1] + 1 if ends else 0:]
            if item["token"].strip().lower() in ("yes", "no")
        ]
        return yes_probability(answers[0]["top_logprobs"]) if answers else 0.0
    return yes_probability(tokens_[0]["top_logprobs"])


def one_fix_chain(host: str, text: str, steps: int, judged: bool) -> list[dict]:
    """Repeatedly fixes the first remaining error. Each step records the text
    and, if `judged`, the probability it beats the previous step."""
    chain = []
    current = text
    for _ in range(steps):
        raw = chat(host, one_fix_prompt(), current, False, 256, 0.0, json_mode=False).strip()
        raw = re.sub(r"^(Text|Corrected):\s*", "", raw).splitlines()[0].strip() if raw else ""
        if not raw or raw == current or difflib.SequenceMatcher(None, raw, current).ratio() < 0.6:
            break
        chain.append({"text": raw, "p": judge(host, current, raw) if judged else None})
        current = raw
    return chain


def chain_result(text: str, chain: list[dict], cutoff: float, steps: int) -> str:
    """The last step before the judge first rejects one, within `steps`."""
    result = text
    for step in chain[:steps]:
        if step["p"] is not None and step["p"] < cutoff:
            break
        result = step["text"]
    return result


def dev_shots(count: int = 6, skip: int = 1000) -> str:
    """Few-shot pairs from CWEB-G dev sentences past the scored prefix."""
    from benchmark_gec import m2_blocks

    blocks = m2_blocks(ROOT / "datasets/benchmarks/cweb-g-dev/gold.m2")[skip:]
    edited, clean = [], []
    for block in blocks:
        source = block.splitlines()[0][2:]
        if not 8 <= len(source.split()) <= 25:
            continue
        corrected, has_edit = corrected_m2(block)
        untouched = all(" noop" in line or "|||noop|||" in line for line in block.splitlines()[1:])
        if has_edit and len(edited) < count:
            edited.append((source, corrected))
        elif untouched and len(clean) < count:
            clean.append((source, source))
        if len(edited) == count and len(clean) == count:
            break
    pairs = [pair for both in zip(clean, edited) for pair in both]
    return "\n".join(f"Text: {detokenize(source)}\n{detokenize(target)}" for source, target in pairs)


REWRITES = {
    "rewrite": REWRITE_PROMPT,
    "rewrite-minimal": REWRITE_MINIMAL_PROMPT,
    "rewrite-careful": REWRITE_CAREFUL_PROMPT,
    "rewrite-cweb-shots": None,
    "rewrite-cweb-shots12": None,
}


@functools.cache
def rewrite_prompt(variant: str) -> str:
    if variant.startswith("rewrite-cweb-shots"):
        instructions = REWRITE_CAREFUL_PROMPT.split("\n\n")[0].replace(" Do not add or remove commas.", "")
        count = int(variant.removeprefix("rewrite-cweb-shots") or 6)
        return f"{instructions}\n\n{dev_shots(count)}"
    return REWRITES[variant]


def load_split(split: str) -> Benchmark:
    directory = ROOT / ("datasets/benchmarks/cweb-g" if split == "test" else "datasets/benchmarks/cweb-g-dev")
    gold = directory / "gold.m2"
    source = directory / "source.txt"
    if not gold.exists():
        extract_member(ARCHIVE, f"/data/m2/CWEB-G.{split}.m2", gold)
    if not source.exists():
        write_lines(source, m2_sources(gold))
    return Benchmark(f"cweb-g-{split}", source, (gold,), "errant")


def detokenize(tokenized: str) -> str:
    """Model input: CWEB sources are tokenized ("do n't", "word .")."""
    from nltk.tokenize.treebank import TreebankWordDetokenizer

    words = tokenized.split()
    # Spaced quotes (" word ") alternate open/close; attach each to its word.
    for mark in ('"', "'"):
        positions = [index for index, word in enumerate(words) if word == mark]
        if len(positions) % 2:
            continue
        for number, index in enumerate(positions):
            opening = number % 2 == 0
            neighbor = index + 1 if opening else index - 1
            if 0 <= neighbor < len(words) and words[neighbor] not in ('"', "'"):
                words[neighbor] = mark + words[neighbor] if opening else words[neighbor] + mark
                words[index] = ""
    text = TreebankWordDetokenizer().detokenize([word for word in words if word])
    text = re.sub(r"([,;:])([\"'])(?=\w)", r"\1 \2", text)
    # CWEB splits "quick-paced" into "quick - paced"; a spaced dash between
    # capitalized words ("Paris - Book Now") is left alone.
    return re.sub(r"(?<=[a-z0-9]) - (?=[a-z0-9])", "-", text)


def chat(host: str, system: str, text: str, reasons: bool, max_tokens: int, temperature: float, json_mode: bool) -> str:
    body = {
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": f"Analyze this text:\n{text}" if json_mode else f"Text: {text}"},
        ],
        "temperature": temperature,
        "max_tokens": max_tokens,
        "seed": random.randrange(1 << 30),
        "chat_template_kwargs": {"enable_thinking": reasons},
    }
    if json_mode:
        body["response_format"] = {"type": "json_object"}
    choice = request_json(f"{host}/v1/chat/completions", body)["choices"][0]
    return choice["message"].get("content") or ""


def structured_once(host: str, variant: str, text: str, temperature: float) -> str:
    accepted = []
    for name, reasons, max_tokens in STRUCTURED[variant]:
        raw = chat(host, pass_prompt(name), text, reasons, max_tokens, temperature, json_mode=True)
        try:
            response = parse_json_response(raw) if raw.strip() else {"edits": []}
        except (ValueError, json.JSONDecodeError):
            continue
        accepted = accepted_edits(response, text, None, accepted)
    return apply_edits(text, accepted)


REASONING = False


def rewrite_once(host: str, variant: str, text: str, temperature: float) -> str:
    raw = chat(
        host, rewrite_prompt(variant), text, REASONING, 1024 if REASONING else 256, temperature, json_mode=False
    ).strip()
    raw = re.sub(r"^(Text|Corrected):\s*", "", raw).splitlines()[0].strip() if raw else ""
    # A rewrite far from the source is a hallucination or a refusal.
    if not raw or difflib.SequenceMatcher(None, raw, text).ratio() < 0.6:
        return text
    return raw


Edit = tuple[int, int, tuple[str, ...]]


def tokens(text: str) -> list[str]:
    from nltk.tokenize import TreebankWordTokenizer

    return [{"``": '"', "''": '"'}.get(token, token) for token in TreebankWordTokenizer().tokenize(text)]


def token_edits(source: list[str], hypothesis: list[str]) -> list[Edit]:
    matcher = difflib.SequenceMatcher(None, source, hypothesis, autojunk=False)
    return [
        (i1, i2, tuple(hypothesis[j1:j2]))
        for tag, i1, i2, j1, j2 in matcher.get_opcodes()
        if tag != "equal"
    ]


def overlaps(first: Edit, second: Edit) -> bool:
    (s1, e1, _), (s2, e2, _) = first, second
    if s1 == e1 and s2 == e2:
        return s1 == s2
    return s1 < e2 and s2 < e1


def voted(edit_sets: list[list[Edit]], votes: int) -> list[Edit]:
    counts = Counter(edit for edits in edit_sets for edit in set(edits))
    chosen: list[Edit] = []
    for edit, count in counts.most_common():
        if count < votes:
            break
        if not any(overlaps(edit, existing) for existing in chosen):
            chosen.append(edit)
    return chosen


def to_source_tokens(source: list[str], base: list[str], edits: list[Edit]) -> list[str]:
    """Moves edits on the model's tokens onto CWEB's tokens; edits that touch
    a span the two tokenizers split differently are dropped."""
    boundary: dict[int, int] = {}
    for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, source, base, autojunk=False).get_opcodes():
        if tag == "equal":
            for offset in range(j2 - j1 + 1):
                boundary[j1 + offset] = i1 + offset
    revised = list(source)
    for start, end, replacement in sorted(edits, reverse=True):
        if start in boundary and end in boundary and boundary[end] - boundary[start] == end - start:
            revised[boundary[start]:boundary[end]] = replacement
    return revised


def generate(host: str, variant: str, tokenized: str, samples: int, temperature: float) -> list[str]:
    text = detokenize(tokenized)
    once = structured_once if variant in STRUCTURED else rewrite_once
    if samples <= 1:
        return [once(host, variant, text, 0.0)]
    return [once(host, variant, text, temperature) for _ in range(samples)]


def correct(tokenized: str, outputs: list[str], votes: int) -> str:
    base, edits = selected_edits(tokenized, outputs, votes)
    return " ".join(to_source_tokens(tokenized.split(), base, edits))


VERIFY_PROMPT = """You check proposed corrections to web text. Answer Yes only if the original has a clear error (a misspelling, wrong word form, agreement error, missing or wrong word, or plainly wrong punctuation) and the change fixes it. Answer No if the original is acceptable, including informal wording, style preferences, optional commas, capitalization choices, numbers, and headings."""


def verify(host: str, base: list[str], edit: Edit) -> float:
    """The model's probability that `edit` fixes a clear error."""
    from nltk.tokenize.treebank import TreebankWordDetokenizer

    detokenize_tokens = TreebankWordDetokenizer().detokenize
    start, end, replacement = edit
    before = detokenize_tokens(base[max(0, start - 3): end + 3])
    after = detokenize_tokens(base[max(0, start - 3): start] + list(replacement) + base[end: end + 3])
    body = {
        "messages": [
            {"role": "system", "content": VERIFY_PROMPT},
            {
                "role": "user",
                "content": f"Text: {detokenize_tokens(base)}\nChange: \"{before}\" -> \"{after}\"\n"
                "Is the original a clear error that this change fixes? Answer Yes or No.",
            },
        ],
        "temperature": 0,
        "max_tokens": 1,
        "logprobs": True,
        "top_logprobs": 10,
        "chat_template_kwargs": {"enable_thinking": False},
    }
    top = request_json(f"{host}/v1/chat/completions", body)["choices"][0]["logprobs"]["content"][0]["top_logprobs"]
    yes = sum(math.exp(item["logprob"]) for item in top if item["token"].strip().lower() == "yes")
    no = sum(math.exp(item["logprob"]) for item in top if item["token"].strip().lower() == "no")
    return yes / (yes + no) if yes + no else 0.0


def selected_edits(tokenized: str, outputs: list[str], votes: int) -> tuple[list[str], list[Edit]]:
    base = tokens(detokenize(tokenized))
    edit_sets = [token_edits(base, tokens(output)) for output in outputs]
    return base, edit_sets[0] if len(outputs) == 1 else voted(edit_sets, votes)


def score(benchmark: Benchmark, lines: list[str], offset: int = 0) -> str:
    """ERRANT span F0.5 on already tokenized predictions."""
    import subprocess
    import tempfile

    from benchmark_gec import m2_blocks

    with tempfile.TemporaryDirectory(prefix="cweb-score-") as temporary:
        temp = Path(temporary)
        sources = benchmark.source.read_text(encoding="utf-8").splitlines()
        write_lines(temp / "source.txt", sources[offset: offset + len(lines)])
        write_lines(temp / "predictions.txt", lines)
        blocks = m2_blocks(benchmark.references[0])[offset: offset + len(lines)]
        (temp / "gold.m2").write_text("\n\n".join(blocks) + "\n\n", encoding="utf-8")
        subprocess.run(
            ["errant_parallel", "-orig", temp / "source.txt", "-cor", temp / "predictions.txt", "-out", temp / "hyp.m2"],
            check=True, capture_output=True,
        )
        result = subprocess.run(
            ["errant_compare", "-hyp", temp / "hyp.m2", "-ref", temp / "gold.m2"],
            check=True, capture_output=True, text=True,
        )
    return result.stdout.strip().splitlines()[-2]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("variant", choices=[*STRUCTURED, *REWRITES, "one-fix", "self-check"])
    parser.add_argument("--follow-up", action="store_true", help="Ask in the same conversation whether the rewrite is better.")
    parser.add_argument("--follow-up-reasoning", action="store_true", help="The follow-up question reasons before answering.")
    parser.add_argument("--steps", type=int, default=4, help="one-fix: most fixes per sentence.")
    parser.add_argument("--judge", action="store_true", help="Ask whether each fixed text beats the previous one, then sweep the cutoff.")
    parser.add_argument("--split", choices=["dev", "test"], default="dev")
    parser.add_argument("--limit", type=int, default=600)
    parser.add_argument("--offset", type=int, default=0, help="Skip this many sentences first (held-out slices).")
    parser.add_argument("--host", default="http://127.0.0.1:8002")
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--samples", type=int, default=1)
    parser.add_argument("--temperature", type=float, default=0.7)
    parser.add_argument("--reasoning", action="store_true", help="Rewrite variants reason before answering.")
    parser.add_argument("--tag", default="", help="Appended to output names, e.g. the model.")
    parser.add_argument("--verify", action="store_true", help="Ask the model to confirm each edit, then sweep the cutoff.")
    parser.add_argument("--verify-votes", type=int, default=0, help="Vote threshold whose edits are verified (default: all samples).")
    parser.add_argument("--output-dir", type=Path, default=ROOT / "runs/cweb-prompt-search")
    args = parser.parse_args()

    benchmark = load_split(args.split)
    sources = benchmark.source.read_text(encoding="utf-8").splitlines()[args.offset:][: args.limit or None]
    global REASONING
    REASONING = args.reasoning
    stem = (
        f"{args.split}-{f'{args.offset}+' if args.offset else ''}{args.limit}-{args.variant}"
        + ("-think" if args.reasoning else "")
        + (f"-{args.tag}" if args.tag else "")
        + (f"-n{args.samples}" if args.samples > 1 else "")
    )
    args.output_dir.mkdir(parents=True, exist_ok=True)
    cutoffs = (0.0, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9)

    def report(name: str, lines: list[str], seconds: float | None = None) -> None:
        changed = sum(line != source for line, source in zip(lines, sources))
        tp, fp, fn, precision, recall, f05 = score(benchmark, lines, args.offset).split()
        timing = f"; {seconds:.0f}s" if seconds is not None else ""
        print(f"{name}: TP {tp} FP {fp} FN {fn} P {precision} R {recall} F0.5 {f05}; {changed}/{len(lines)} changed{timing}", flush=True)

    if args.variant == "self-check":
        path = args.output_dir / f"{stem}.jsonl"
        started = time.perf_counter()
        if path.exists():
            rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
        else:
            with ThreadPoolExecutor(args.workers) as pool:
                rows = list(pool.map(lambda source: self_check(args.host, detokenize(source)), sources))
            path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
        elapsed = time.perf_counter() - started
        for cutoff in cutoffs:
            lines = [
                correct(source, [row["text"] if row["p"] >= cutoff else detokenize(source)], 1)
                for source, row in zip(sources, rows)
            ]
            report(f"{stem} self>={cutoff}", lines, elapsed if cutoff == 0 else None)
        return 0

    if args.variant == "one-fix":
        path = args.output_dir / f"{stem}-steps{args.steps}{'-judged' if args.judge else ''}.jsonl"
        started = time.perf_counter()
        if path.exists():
            chains = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
        else:
            with ThreadPoolExecutor(args.workers) as pool:
                chains = list(pool.map(
                    lambda source: one_fix_chain(args.host, detokenize(source), args.steps, args.judge), sources
                ))
            path.write_text("".join(json.dumps(row) + "\n" for row in chains), encoding="utf-8")
        elapsed = time.perf_counter() - started
        for steps in range(1, args.steps + 1):
            lines = [correct(s, [chain_result(detokenize(s), c, 0.0, steps)], 1) for s, c in zip(sources, chains)]
            report(f"{stem} steps<={steps}", lines, elapsed)
        if args.judge:
            for cutoff in cutoffs[1:]:
                lines = [correct(s, [chain_result(detokenize(s), c, cutoff, args.steps)], 1) for s, c in zip(sources, chains)]
                report(f"{stem} steps<={args.steps} judge>={cutoff}", lines)
        return 0

    samples_path = args.output_dir / f"{stem}.jsonl"
    started = time.perf_counter()
    if samples_path.exists():
        outputs = [json.loads(line) for line in samples_path.read_text(encoding="utf-8").splitlines()]
    else:
        with ThreadPoolExecutor(args.workers) as pool:
            outputs = list(pool.map(
                lambda source: generate(args.host, args.variant, source, args.samples, args.temperature),
                sources,
            ))
        args.output_dir.mkdir(parents=True, exist_ok=True)
        samples_path.write_text("".join(json.dumps(row) + "\n" for row in outputs), encoding="utf-8")
    elapsed = time.perf_counter() - started
    if args.follow_up:
        follow_path = args.output_dir / f"{stem}-followup{'-think' if args.follow_up_reasoning else ''}.jsonl"
        texts = [detokenize(source) for source in sources]
        started = time.perf_counter()
        if follow_path.exists():
            probabilities = [json.loads(line) for line in follow_path.read_text(encoding="utf-8").splitlines()]
        else:
            with ThreadPoolExecutor(args.workers) as pool:
                probabilities = list(pool.map(
                    lambda item: follow_up(args.host, args.variant, item[0], item[1][0], args.follow_up_reasoning)
                    if item[1][0] != item[0] else 1.0,
                    zip(texts, outputs),
                ))
            follow_path.write_text("".join(json.dumps(p) + "\n" for p in probabilities), encoding="utf-8")
        follow_seconds = time.perf_counter() - started
        for cutoff in cutoffs:
            lines = [
                correct(source, row if p >= cutoff else [text], 1)
                for source, text, row, p in zip(sources, texts, outputs, probabilities)
            ]
            label = "followup-think" if args.follow_up_reasoning else "followup"
            report(f"{stem} {label}>={cutoff}", lines, follow_seconds if cutoff == 0 else None)
        return 0
    if args.judge:
        judge_path = args.output_dir / f"{stem}-judge.jsonl"
        texts = [detokenize(source) for source in sources]
        if judge_path.exists():
            probabilities = [json.loads(line) for line in judge_path.read_text(encoding="utf-8").splitlines()]
        else:
            with ThreadPoolExecutor(args.workers) as pool:
                probabilities = list(pool.map(
                    lambda item: judge(args.host, item[0], item[1][0]) if item[1][0] != item[0] else 1.0,
                    zip(texts, outputs),
                ))
            judge_path.write_text("".join(json.dumps(p) + "\n" for p in probabilities), encoding="utf-8")
        for cutoff in cutoffs:
            lines = [
                correct(source, row if p >= cutoff else [text], 1)
                for source, text, row, p in zip(sources, texts, outputs, probabilities)
            ]
            report(f"{stem} judge>={cutoff}", lines)
        return 0
    if args.verify:
        votes = args.verify_votes or args.samples
        verify_path = args.output_dir / f"{stem}v{votes}-verify.jsonl"
        chosen = [selected_edits(source, row, votes) for source, row in zip(sources, outputs)]
        if verify_path.exists():
            probabilities = [json.loads(line) for line in verify_path.read_text(encoding="utf-8").splitlines()]
        else:
            with ThreadPoolExecutor(args.workers) as pool:
                probabilities = list(pool.map(
                    lambda item: [verify(args.host, item[0], edit) for edit in item[1]], chosen
                ))
            verify_path.write_text("".join(json.dumps(row) + "\n" for row in probabilities), encoding="utf-8")
        for cutoff in (0.0, 0.5, 0.7, 0.8, 0.9, 0.95, 0.98, 0.99):
            lines = [
                " ".join(to_source_tokens(
                    source.split(), base, [edit for edit, p in zip(edits, row) if p >= cutoff]
                ))
                for source, (base, edits), row in zip(sources, chosen, probabilities)
            ]
            changed = sum(line != source for line, source in zip(lines, sources))
            tp, fp, fn, precision, recall, f05 = score(benchmark, lines, args.offset).split()
            print(
                f"{stem}v{votes} verify>={cutoff}: TP {tp} FP {fp} FN {fn} P {precision} R {recall} "
                f"F0.5 {f05}; {changed}/{len(lines)} changed",
                flush=True,
            )
        return 0
    thresholds = [1] if args.samples <= 1 else range(1, args.samples + 1)
    for votes in thresholds:
        lines = [correct(source, row, votes) for source, row in zip(sources, outputs)]
        name = stem + (f"v{votes}" if args.samples > 1 else "")
        write_lines(args.output_dir / f"{name}.txt", lines)
        changed = sum(line != source for line, source in zip(lines, sources))
        tp, fp, fn, precision, recall, f05 = score(benchmark, lines, args.offset).split()
        print(
            f"{name}: TP {tp} FP {fp} FN {fn} P {precision} R {recall} F0.5 {f05}; "
            f"{changed}/{len(lines)} changed; {elapsed:.0f}s",
            flush=True,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
