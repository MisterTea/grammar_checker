"""The macOS grammar pass (`GrammarRewrite.swift`): rewrite, follow-up check,
then the rewrite's grammar changes as edits.

The model rewrites the text with clear errors fixed. In the same conversation
it is asked whether the rewrite is actually better, and the rewrite is kept
only if "Yes" has a probability of at least `CUTOFF`. Word-level differences
become edits; differences that only touch punctuation or capitalization, and
single misspelled words, are left to the punctuation and spelling passes.
"""

from __future__ import annotations

from collections.abc import Callable
import json
import math
import re
from pathlib import Path

PROMPTS = Path(__file__).parent / "prompts"
REWRITE_PROMPT = PROMPTS / "e2b_grammar_rewrite.txt"
CHECK_PROMPT = PROMPTS / "e2b_grammar_check.txt"
CUTOFF = 0.7
MIN_SIMILARITY = 0.6


def user(text: str) -> str:
    return f"Text: {text}"


def cleaned(output: str) -> str:
    """The rewrite's first line, without an echoed "Text:" or "Corrected:"."""
    lines = output.strip().splitlines()
    return re.sub(r"^(Text|Corrected):\s*", "", lines[0]).strip() if lines else ""


def lcs_length(a: list, b: list) -> int:
    previous = [0] * (len(b) + 1)
    for x in a:
        current = [0]
        for j, y in enumerate(b):
            current.append(previous[j] + 1 if x == y else max(previous[j + 1], current[j]))
        previous = current
    return previous[-1]


def similarity(a: str, b: str) -> float:
    return 2 * lcs_length(list(a), list(b)) / (len(a) + len(b)) if a or b else 1.0


def words(text: str) -> list[tuple[int, int]]:
    """Python index ranges of whitespace-separated words."""
    return [match.span() for match in re.finditer(r"\S+", text)]


def hunks(source: list[str], target: list[str]) -> list[tuple[int, int, int, int]]:
    """Maximal unequal runs between `source` and `target` tokens along one
    longest common subsequence: (source start, end, target start, end)."""
    n, m = len(source), len(target)
    table = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            table[i][j] = (
                table[i + 1][j + 1] + 1 if source[i] == target[j] else max(table[i + 1][j], table[i][j + 1])
            )
    result, i, j = [], 0, 0
    start = None
    while i < n or j < m:
        if i < n and j < m and source[i] == target[j]:
            if start:
                result.append((*start, i, j))
                start = None
            i, j = i + 1, j + 1
            continue
        start = start or (i, j)
        if j < m and (i == n or table[i][j + 1] >= table[i + 1][j]):
            j += 1
        else:
            i += 1
    if start:
        result.append((*start, n, m))
    return [(s, i_end, t, j_end) for (s, t, i_end, j_end) in result]


def letters(text: str) -> str:
    return "".join(character for character in text.lower() if character.isalnum())


def edits(text: str, rewrite: str, misspelled: Callable[[str], bool]) -> list[dict]:
    """The rewrite's grammar changes as edits on `text`. Offsets are UTF-16."""
    if not rewrite or similarity(text, rewrite) < MIN_SIMILARITY:
        return []
    source_spans, target_spans = words(text), words(rewrite)
    source = [text[a:b] for a, b in source_spans]
    target = [rewrite[a:b] for a, b in target_spans]
    result = []
    for s, s_end, t, t_end in hunks(source, target):
        # An insertion replaces the word before it (or after, at the start).
        if s == s_end:
            if s > 0 and t > 0:
                s, t = s - 1, t - 1
            elif s_end < len(source) and t_end < len(target):
                s_end, t_end = s_end + 1, t_end + 1
            else:
                continue
        start, end = source_spans[s][0], source_spans[s_end - 1][1]
        replacement = rewrite[target_spans[t][0]:target_spans[t_end - 1][1]] if t < t_end else ""
        original = text[start:end]
        if letters(original) == letters(replacement):
            continue
        if s_end - s == 1 and t_end - t == 1 and misspelled(original):
            continue
        if not replacement:
            # A deletion also removes the space before the word.
            start = source_spans[s - 1][1] if s > 0 else start
            original = text[start:end]
        result.append({
            "source": original,
            "replacement": replacement,
            "category": "grammar",
            "rationale": "Grammar correction.",
            "start": len(text[:start].encode("utf-16-le")) // 2,
            "length": len(original.encode("utf-16-le")) // 2,
            "confidence": 0.95,
        })
    return result


def yes_probability(top_logprobs: list[dict]) -> float:
    def probability(word: str) -> float:
        return sum(math.exp(item["logprob"]) for item in top_logprobs if item["token"].strip().lower() == word)

    yes, no = probability("yes"), probability("no")
    return yes / (yes + no) if yes + no else 0.0


def check(
    text: str,
    complete: Callable[[dict], dict],
    misspelled: Callable[[str], bool],
) -> str:
    """Runs the pass through `complete` (a chat-completions call) and returns
    the edits as the app's JSON envelope."""
    system = REWRITE_PROMPT.read_text(encoding="utf-8").strip()
    messages = [{"role": "system", "content": system}, {"role": "user", "content": user(text)}]
    choice = complete({
        "messages": messages,
        "temperature": 0,
        "max_tokens": 256,
        "chat_template_kwargs": {"enable_thinking": False},
    })["choices"][0]
    rewrite = cleaned(choice["message"].get("content") or "")
    found = edits(text, rewrite, misspelled)
    if found:
        choice = complete({
            "messages": [
                *messages,
                {"role": "assistant", "content": rewrite},
                {"role": "user", "content": CHECK_PROMPT.read_text(encoding="utf-8").strip()},
            ],
            "temperature": 0,
            "max_tokens": 1,
            "logprobs": True,
            "top_logprobs": 10,
            "chat_template_kwargs": {"enable_thinking": False},
        })["choices"][0]
        tokens = (choice.get("logprobs") or {}).get("content") or []
        if not tokens or yes_probability(tokens[0]["top_logprobs"]) < CUTOFF:
            found = []
    return json.dumps({"edits": found}, ensure_ascii=False)


def native_misspelled(word: str) -> bool:
    """NSSpellChecker, as the app uses (needs pyobjc-framework-Cocoa)."""
    import AppKit

    checker = AppKit.NSSpellChecker.sharedSpellChecker()
    stripped = word.strip(".,;:!?\"'()[]{}")
    if not stripped:
        return False
    return checker.checkSpellingOfString_startingAt_(stripped, 0).location != AppKit.NSNotFound
