#!/usr/bin/env python3
"""Download, run, and locally score standard English GEC benchmarks.

Supported benchmarks:
  conll14   CoNLL-2014 test set, official MaxMatch F0.5
  jfleg     JFLEG test set, official GLEU
  cweb-g    CWEB general test set, ERRANT F0.5
  cweb-s    CWEB sponsored/professional test set, ERRANT F0.5
  bea60k    NeuSpell BEA-60K spelling set, exact/token recovery metrics
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
from dataclasses import dataclass
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import unicodedata
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

try:
    from .benchmark_style import (
        RECOVERY_SYSTEM_PROMPT,
        apply_edits,
        generate_openai,
        parse_json_response,
        two_call_edits,
    )
except ImportError:
    from benchmark_style import (
        RECOVERY_SYSTEM_PROMPT,
        apply_edits,
        generate_openai,
        parse_json_response,
        two_call_edits,
    )


DEFAULT_ROOT = Path("datasets/benchmarks")
CONLL_URL = "https://www.comp.nus.edu.sg/~nlp/conll14st/conll14st-test-data.tar.gz"
M2SCORER_URL = (
    "https://api.github.com/repos/Katsumata420/m2scorer_python3/tarball/master"
)
JFLEG_URL = "https://api.github.com/repos/keisks/jfleg/tarball/master"
CWEB_URL = "https://api.github.com/repos/SimonHFL/CWEB/tarball/master"
BEA60K_CLEAN_URL = (
    "https://drive.usercontent.google.com/download"
    "?id=10VtrEThrDIiuFJf0gj4LeGDdP-y-yR--&export=download&confirm=t"
)
BEA60K_NOISY_URL = (
    "https://drive.usercontent.google.com/download"
    "?id=16AMIb6FVltgRR8xv8h7qacDUX8cOQK9d&export=download&confirm=t"
)
BENCHMARKS = ("c4-500", "conll14", "jfleg", "cweb-g", "cweb-s", "bea60k")


@dataclass(frozen=True)
class Benchmark:
    name: str
    source: Path
    references: tuple[Path, ...]
    scorer: str


def download(url: str, destination: Path) -> Path:
    if destination.exists() and destination.stat().st_size:
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    print(f"Downloading {url}")
    request = Request(url, headers={"User-Agent": "grammar-checker-benchmarks/1.0"})
    with urlopen(request) as response, destination.open("wb") as output:
        shutil.copyfileobj(response, output)
    return destination


def extract_member(archive: Path, suffix: str, destination: Path) -> Path:
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive, "r:gz") as bundle:
        matches = [
            member
            for member in bundle.getmembers()
            if member.isfile() and member.name.endswith(suffix)
        ]
        if len(matches) != 1:
            raise RuntimeError(
                f"Expected one archive member ending in {suffix!r}; found {len(matches)}"
            )
        source = bundle.extractfile(matches[0])
        if source is None:
            raise RuntimeError(f"Could not read {matches[0].name}")
        with destination.open("wb") as output:
            shutil.copyfileobj(source, output)
    return destination


def read_lines(path: Path) -> list[str]:
    return path.read_text(encoding="utf-8").splitlines()


def write_lines(path: Path, lines: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f"{line}\n" for line in lines), encoding="utf-8")


def m2_blocks(path: Path) -> list[str]:
    text = path.read_text(encoding="utf-8").strip()
    return re.split(r"\n\s*\n", text) if text else []


def m2_sources(path: Path) -> list[str]:
    sources = []
    for block in m2_blocks(path):
        source_line = next(
            (line for line in block.splitlines() if line.startswith("S ")), None
        )
        if source_line is None:
            raise ValueError(f"M2 block has no source line in {path}")
        sources.append(source_line[2:])
    return sources


def write_m2_prefix(source: Path, destination: Path, count: int) -> None:
    blocks = m2_blocks(source)[:count]
    destination.write_text("\n\n".join(blocks) + "\n\n", encoding="utf-8")


def benchmark_tokens(text: str) -> list[str]:
    from nltk.tokenize import TreebankWordTokenizer

    text = re.sub(r"(?<=\w)-(?=\w)", " - ", text)
    return TreebankWordTokenizer().tokenize(text)


def tokenized_predictions(benchmark: Benchmark, lines: list[str]) -> list[str]:
    sources = read_lines(benchmark.source)
    normalized = []
    for source, prediction in zip(sources, lines):
        if prediction == source:
            normalized.append(prediction)
        else:
            normalized.append(" ".join(benchmark_tokens(prediction)))
    return normalized


def prepare_conll14(root: Path) -> Benchmark:
    directory = root / "conll14"
    archive = download(CONLL_URL, root / "downloads" / "conll14.tar.gz")
    gold = extract_member(
        archive, "/noalt/official-2014.combined.m2", directory / "gold.m2"
    )
    source = directory / "source.txt"
    write_lines(source, m2_sources(gold))

    scorer_archive = download(
        M2SCORER_URL, root / "downloads" / "m2scorer-python3.tar.gz"
    )
    scorer_dir = directory / "m2scorer"
    for filename in ("m2scorer.py", "levenshtein.py", "util.py"):
        extract_member(
            scorer_archive, f"/scripts/{filename}", scorer_dir / filename
        )
    return Benchmark("conll14", source, (gold,), "m2")


def prepare_jfleg(root: Path) -> Benchmark:
    directory = root / "jfleg"
    archive = download(JFLEG_URL, root / "downloads" / "jfleg.tar.gz")
    source = extract_member(archive, "/test/test.src", directory / "source.txt")
    references = tuple(
        extract_member(archive, f"/test/test.ref{i}", directory / f"ref{i}.txt")
        for i in range(4)
    )
    extract_member(archive, "/eval/gleu.py", directory / "gleu.py")
    return Benchmark("jfleg", source, references, "gleu")


def prepare_cweb(root: Path, variant: str) -> Benchmark:
    name = f"cweb-{variant.lower()}"
    directory = root / name
    archive = download(CWEB_URL, root / "downloads" / "cweb.tar.gz")
    gold = extract_member(
        archive,
        f"/data/m2/CWEB-{variant.upper()}.test.m2",
        directory / "gold.m2",
    )
    source = directory / "source.txt"
    write_lines(source, m2_sources(gold))
    return Benchmark(name, source, (gold,), "errant")


def prepare_bea60k(root: Path) -> Benchmark:
    directory = root / "bea60k"
    source = download(BEA60K_NOISY_URL, directory / "source.txt")
    reference = download(BEA60K_CLEAN_URL, directory / "reference.txt")
    if len(read_lines(source)) != len(read_lines(reference)):
        raise RuntimeError("BEA-60K source and reference lengths do not match")
    return Benchmark("bea60k", source, (reference,), "spelling")


def prepare_c4(root: Path) -> Benchmark:
    directory = root / "c4-500"
    source = directory / "source.txt"
    reference = directory / "reference.txt"
    if source.exists() and reference.exists():
        return Benchmark("c4-500", source, (reference,), "legacy")

    dataset = Path("datasets/C4_200M.tsv-00000-of-00010")
    if not dataset.exists():
        raise FileNotFoundError(f"Legacy benchmark dataset not found: {dataset}")
    sources: list[str] = []
    references: list[str] = []
    with dataset.open("r", encoding="utf-8") as handle:
        for row in csv.reader(handle, delimiter="\t"):
            if len(row) < 2:
                continue
            sources.append(row[0])
            references.append(row[1])
            if len(sources) == 500:
                break
    write_lines(source, sources)
    write_lines(reference, references)
    return Benchmark("c4-500", source, (reference,), "legacy")


def prepare(name: str, root: Path) -> Benchmark:
    if name == "c4-500":
        return prepare_c4(root)
    if name == "conll14":
        return prepare_conll14(root)
    if name == "jfleg":
        return prepare_jfleg(root)
    if name == "cweb-g":
        return prepare_cweb(root, "G")
    if name == "cweb-s":
        return prepare_cweb(root, "S")
    if name == "bea60k":
        return prepare_bea60k(root)
    raise ValueError(f"Unknown benchmark: {name}")


def validate_predictions(benchmark: Benchmark, predictions: Path) -> list[str]:
    source_count = len(read_lines(benchmark.source))
    lines = read_lines(predictions)
    if not lines:
        raise ValueError(f"No predictions found in {predictions}")
    if len(lines) > source_count:
        raise ValueError(
            f"{predictions} has {len(lines)} lines; {benchmark.name} has "
            f"{source_count} examples"
        )
    if len(lines) < source_count:
        print(
            f"WARNING: partial score on {len(lines)}/{source_count} examples; "
            "do not compare it with published full-set results.",
            file=sys.stderr,
        )
    return lines


def run_command(command: list[str]) -> None:
    print("+", " ".join(command))
    subprocess.run(command, check=True)


def score_m2(benchmark: Benchmark, lines: list[str], root: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="gec-score-") as temporary:
        temp = Path(temporary)
        normalized = temp / "predictions.txt"
        write_lines(normalized, tokenized_predictions(benchmark, lines))
        gold = benchmark.references[0]
        if len(lines) < len(read_lines(benchmark.source)):
            gold_prefix = temp / "gold.m2"
            write_m2_prefix(gold, gold_prefix, len(lines))
            gold = gold_prefix
        scorer = root / "conll14" / "m2scorer" / "m2scorer.py"
        run_command([sys.executable, str(scorer), str(normalized), str(gold)])


def score_gleu(benchmark: Benchmark, lines: list[str]) -> None:
    with tempfile.TemporaryDirectory(prefix="gec-score-") as temporary:
        temp = Path(temporary)
        count = len(lines)
        source = temp / "source.txt"
        write_lines(source, read_lines(benchmark.source)[:count])
        references = []
        for index, reference in enumerate(benchmark.references):
            path = temp / f"ref{index}.txt"
            write_lines(path, read_lines(reference)[:count])
            references.append(path)
        predictions = temp / "predictions.txt"
        write_lines(predictions, tokenized_predictions(benchmark, lines))
        scorer = benchmark.source.parent / "gleu.py"
        run_command(
            [
                sys.executable,
                str(scorer),
                "-s",
                str(source),
                "-r",
                *(str(path) for path in references),
                "--hyp",
                str(predictions),
            ]
        )


def score_errant(benchmark: Benchmark, lines: list[str]) -> None:
    errant_parallel = shutil.which("errant_parallel")
    errant_compare = shutil.which("errant_compare")
    if not errant_parallel or not errant_compare:
        raise RuntimeError("ERRANT commands not found; run `uv sync` first.")
    try:
        import spacy

        spacy.load("en_core_web_sm")
    except Exception as exc:
        raise RuntimeError(
            "ERRANT needs spaCy's English model. Run "
            "`uv run python -m spacy download en_core_web_sm`."
        ) from exc

    with tempfile.TemporaryDirectory(prefix="gec-score-") as temporary:
        temp = Path(temporary)
        count = len(lines)
        source = temp / "source.txt"
        predictions = temp / "predictions.txt"
        hypothesis = temp / "hypothesis.m2"
        gold = temp / "gold.m2"
        write_lines(source, read_lines(benchmark.source)[:count])
        write_lines(predictions, tokenized_predictions(benchmark, lines))
        write_m2_prefix(benchmark.references[0], gold, count)
        run_command(
            [
                errant_parallel,
                "-orig",
                str(source),
                "-cor",
                str(predictions),
                "-out",
                str(hypothesis),
            ]
        )
        run_command([errant_compare, "-hyp", str(hypothesis), "-ref", str(gold)])


def score_spelling(benchmark: Benchmark, lines: list[str]) -> None:
    from rapidfuzz.distance import Levenshtein

    sources = read_lines(benchmark.source)[: len(lines)]
    references = read_lines(benchmark.references[0])[: len(lines)]
    source_token_rows = [
        [token.casefold() for token in benchmark_tokens(source)] for source in sources
    ]
    reference_token_rows = [
        [token.casefold() for token in benchmark_tokens(reference)]
        for reference in references
    ]
    prediction_token_rows = [
        [token.casefold() for token in benchmark_tokens(prediction)]
        for prediction in lines
    ]
    exact = sum(
        prediction == reference
        for prediction, reference in zip(prediction_token_rows, reference_token_rows)
    )
    total_tokens = 0
    correct_tokens = 0
    error_tokens = 0
    recovered_tokens = 0
    aligned_examples = 0
    source_distance = 0
    prediction_distance = 0
    reference_characters = 0
    for source_tokens, reference_tokens, prediction_tokens in zip(
        source_token_rows, reference_token_rows, prediction_token_rows
    ):
        source_text = " ".join(source_tokens)
        reference_text = " ".join(reference_tokens)
        prediction_text = " ".join(prediction_tokens)
        source_distance += Levenshtein.distance(source_text, reference_text)
        prediction_distance += Levenshtein.distance(prediction_text, reference_text)
        reference_characters += len(reference_text)
        if len(source_tokens) != len(reference_tokens) or len(prediction_tokens) != len(
            reference_tokens
        ):
            continue
        aligned_examples += 1
        for source_token, reference_token, prediction_token in zip(
            source_tokens, reference_tokens, prediction_tokens
        ):
            total_tokens += 1
            correct_tokens += prediction_token == reference_token
            if source_token != reference_token:
                error_tokens += 1
                recovered_tokens += prediction_token == reference_token
    print(f"Examples: {len(lines)}")
    print(f"Normalized exact match: {exact / len(lines):.4%} ({exact}/{len(lines)})")
    if reference_characters:
        print(
            f"Character error rate: "
            f"{prediction_distance / reference_characters:.4%}"
        )
    if source_distance:
        print(
            f"Character error reduction: "
            f"{(source_distance - prediction_distance) / source_distance:.4%}"
        )
    if total_tokens:
        print(
            f"Token accuracy: {correct_tokens / total_tokens:.4%} "
            f"({correct_tokens}/{total_tokens})"
        )
    if error_tokens:
        print(
            f"Word correction rate: {recovered_tokens / error_tokens:.4%} "
            f"({recovered_tokens}/{error_tokens})"
        )
    print(f"Token-aligned examples: {aligned_examples}/{len(lines)}")


def score_legacy(benchmark: Benchmark, lines: list[str]) -> None:
    import language_tool_python

    from lt_eval import ensure_java_available

    sources = read_lines(benchmark.source)[: len(lines)]
    references = read_lines(benchmark.references[0])[: len(lines)]
    exact = sum(
        prediction.strip() == reference.strip()
        for prediction, reference in zip(lines, references)
    )
    ensure_java_available()
    tool = language_tool_python.LanguageTool("en-US")
    passed = 0
    failed = 0
    skipped = 0
    try:
        for source, prediction in zip(sources, lines):
            if not tool.check(source):
                skipped += 1
            elif not prediction.strip() or tool.check(prediction):
                failed += 1
            else:
                passed += 1
    finally:
        tool.close()
    decided = passed + failed
    print(f"Examples: {len(lines)}")
    print(f"Exact match: {exact / len(lines):.4%} ({exact}/{len(lines)})")
    print(f"LanguageTool clean: {passed}")
    print(f"LanguageTool issues: {failed}")
    print(f"Source already clean: {skipped}")
    if decided:
        print(f"LanguageTool accuracy: {passed / decided:.4%}")


def score(benchmark: Benchmark, predictions: Path, root: Path) -> None:
    lines = validate_predictions(benchmark, predictions)
    if benchmark.scorer == "m2":
        score_m2(benchmark, lines, root)
    elif benchmark.scorer == "gleu":
        score_gleu(benchmark, lines)
    elif benchmark.scorer == "errant":
        score_errant(benchmark, lines)
    elif benchmark.scorer == "spelling":
        score_spelling(benchmark, lines)
    else:
        score_legacy(benchmark, lines)


def clean_generation(text: str) -> str:
    if "==========\n" in text:
        text = text.split("==========\n")[-1]
    if "</think>" in text:
        text = text.split("</think>")[-1]
    for token in (
        "<channel|>",
        "<|channel>",
        "<turn|>",
        "<end_of_turn>",
        "<eos>",
        "<|corrected_end|>",
        "<|endoftext|>",
    ):
        text = text.replace(token, "")
    return " ".join(text.split())


def valid_generation(source: str, generation: str) -> bool:
    if not generation:
        return False
    # English benchmark output should not lose every ASCII letter. This catches
    # rare backend degeneration into a single token from another script.
    if re.search(r"[A-Za-z]", source) and not re.search(r"[A-Za-z]", generation):
        return False
    for character in generation:
        if (
            ord(character) > 127
            and character.isalpha()
            and "LATIN" not in unicodedata.name(character, "")
            and character not in source
        ):
            return False
    return True


def run_mlx(
    benchmark: Benchmark,
    model_name: str,
    output: Path,
    limit: int,
    max_tokens: int,
) -> None:
    from mlx_lm import generate, load

    from check_mlx import build_prompt

    sources = read_lines(benchmark.source)
    if limit:
        sources = sources[:limit]
    print(f"Loading {model_name}")
    model, tokenizer = load(model_name)
    predictions = []
    for index, source in enumerate(sources, start=1):
        response = generate(
            model,
            tokenizer,
            prompt=build_prompt(tokenizer, source),
            max_tokens=max_tokens,
            verbose=False,
        )
        predictions.append(clean_generation(response))
        if index % 10 == 0 or index == len(sources):
            print(f"Generated {index}/{len(sources)}")
    write_lines(output, predictions)
    print(f"Wrote {output}")


T5_TASK_PREFIXES = {"Unbabel/gec-t5_small": "gec: "}
T5_TOKENIZERS = {"Unbabel/gec-t5_small": "t5-small"}


def t5_task_prefix(model_name: str) -> str:
    return T5_TASK_PREFIXES.get(model_name, "grammar: ")


def t5_sentences(text: str) -> list[str]:
    return [part for part in re.split(r"(?<=[.!?])\s+(?=\S)", text.strip()) if part]


def run_transformers_t5(
    benchmark: Benchmark,
    model_name: str,
    output: Path,
    limit: int,
    max_tokens: int,
    resume: bool,
    batch_size: int,
) -> None:
    import torch
    from transformers import AutoModelForSeq2SeqLM, AutoTokenizer

    if batch_size < 1:
        raise ValueError("--batch-size must be at least 1")
    sources = read_lines(benchmark.source)
    if limit:
        sources = sources[:limit]
    completed = read_lines(output) if resume and output.exists() else []
    if len(completed) > len(sources):
        raise ValueError(
            f"Cannot resume: {output} has more lines than the requested benchmark."
        )
    for index, (source, prediction) in enumerate(zip(sources, completed)):
        if valid_generation(source, prediction):
            continue
        print(
            f"Invalid saved prediction at line {index + 1}; "
            f"regenerating from that point.",
            file=sys.stderr,
            flush=True,
        )
        completed = completed[:index]
        write_lines(output, completed)
        break

    device = "mps" if torch.backends.mps.is_available() else "cpu"
    print(f"Loading {model_name} on {device}", flush=True)
    tokenizer = AutoTokenizer.from_pretrained(T5_TOKENIZERS.get(model_name, model_name))
    prefix = t5_task_prefix(model_name)
    model = AutoModelForSeq2SeqLM.from_pretrained(model_name).to(device)
    model.eval()

    output.parent.mkdir(parents=True, exist_ok=True)
    pending = sources[len(completed) :]
    mode = "a" if completed else "w"
    started = time.perf_counter()
    with output.open(mode, encoding="utf-8") as handle, torch.inference_mode():
        for offset in range(0, len(pending), batch_size):
            source_batch = pending[offset : offset + batch_size]
            inputs = tokenizer(
                [f"{prefix}{source}" for source in source_batch],
                padding=True,
                truncation=True,
                max_length=512,
                return_tensors="pt",
            ).to(device)
            generated = model.generate(
                **inputs,
                num_beams=5,
                min_length=1,
                max_new_tokens=max_tokens,
                early_stopping=True,
            )
            predictions = tokenizer.batch_decode(
                generated, skip_special_tokens=True
            )
            cleaned_predictions = []
            for source, prediction in zip(source_batch, predictions):
                cleaned = clean_generation(prediction)
                if not valid_generation(source, cleaned):
                    print(
                        "WARNING: T5 returned an invalid batched correction; "
                        "retrying that example individually.",
                        file=sys.stderr,
                        flush=True,
                    )
                    def correct_individually(text: str) -> str:
                        retry_inputs = tokenizer(
                            f"{prefix}{text}",
                            truncation=True,
                            max_length=512,
                            return_tensors="pt",
                        ).to(device)
                        # Greedy avoids a deterministic five-beam degeneration
                        # on very short inputs; some inputs instead degenerate
                        # into pad tokens, which beam search can avoid once
                        # the pad token is suppressed.
                        for retry_options in (
                            {"num_beams": 1},
                            {
                                "num_beams": 5,
                                "suppress_tokens": [tokenizer.pad_token_id],
                            },
                        ):
                            retry_generated = model.generate(
                                **retry_inputs,
                                min_length=1,
                                max_new_tokens=max_tokens,
                                **retry_options,
                            )
                            retried = clean_generation(
                                tokenizer.decode(
                                    retry_generated[0], skip_special_tokens=True
                                )
                            )
                            if valid_generation(text, retried):
                                return retried
                        return retried

                    cleaned = correct_individually(source)
                    sentences = t5_sentences(source)
                    if not valid_generation(source, cleaned) and len(sentences) > 1:
                        # Sentence-level checkpoints can emit EOS immediately
                        # for multi-sentence inputs longer than they were
                        # trained on, so correct each sentence separately.
                        print(
                            "WARNING: retrying a multi-sentence example "
                            "one sentence at a time.",
                            file=sys.stderr,
                            flush=True,
                        )
                        cleaned = " ".join(
                            correct_individually(sentence) for sentence in sentences
                        )
                    if not valid_generation(source, cleaned):
                        raise RuntimeError(
                            "T5 returned invalid batched and individual corrections "
                            f"for {source[:200]!r}: {cleaned[:200]!r}"
                        )
                cleaned_predictions.append(cleaned)
            for cleaned in cleaned_predictions:
                handle.write(cleaned + "\n")
            handle.flush()
            index = len(completed) + offset + len(source_batch)
            if index % 100 < batch_size or index == len(sources):
                elapsed = time.perf_counter() - started
                new_count = index - len(completed)
                print(
                    f"Generated {index}/{len(sources)} "
                    f"({elapsed / new_count:.3f}s/example, batch={batch_size})",
                    flush=True,
                )
    elapsed = time.perf_counter() - started
    if pending:
        print(
            f"Wrote {output}; generated {len(pending)} examples in {elapsed:.1f}s "
            f"({elapsed / len(pending):.3f}s/example, batch={batch_size})"
        )


BENCHMARK_SYSTEM_PROMPT = """You are a grammar and spelling checker.
Return the corrected text only. Do not add explanations.
Make the minimal changes needed to correct grammar, spelling, and punctuation.
Preserve the original meaning and formatting."""

PROMPTS = Path(__file__).with_name("prompts")
CORRECTIONS_SYSTEM_PROMPT = (PROMPTS / "e4b_corrections.txt").read_text(encoding="utf-8").strip()
STYLE_SYSTEM_PROMPT = (PROMPTS / "e4b_style.txt").read_text(encoding="utf-8").strip()


def ollama_request(url: str, payload: dict) -> dict:
    request = Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    last_error: Exception | None = None
    for attempt in range(3):
        try:
            with urlopen(request, timeout=300) as response:
                return json.loads(response.read().decode("utf-8"))
        except HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            last_error = RuntimeError(f"HTTP {exc.code}: {detail}")
            if "token repeat limit reached" in detail:
                break
            if attempt < 2:
                time.sleep(2**attempt)
        except (URLError, TimeoutError, ConnectionError) as exc:
            last_error = exc
            if attempt < 2:
                time.sleep(2**attempt)
    raise RuntimeError(f"HTTP request failed after 3 attempts: {last_error}")


def ollama_profile(model_name: str, requested: str) -> str:
    if requested != "auto":
        return requested
    lowered = model_name.lower()
    if "grmr-v3-g4b" in lowered:
        return "grmr-g"
    if "grmr-v3-q4b" in lowered:
        return "grmr-q"
    return "gemma"


def unload_other_ollama_models(model_name: str, host: str) -> None:
    with urlopen(f"{host.rstrip('/')}/api/ps", timeout=30) as response:
        running = json.loads(response.read().decode("utf-8")).get("models", [])
    for model in running:
        running_name = model.get("name", "")
        if running_name and running_name != model_name:
            ollama_request(
                f"{host.rstrip('/')}/api/generate",
                {"model": running_name, "keep_alive": 0},
            )
            print(f"Unloaded resident Ollama model: {running_name}", flush=True)


def generate_ollama(
    model_name: str,
    profile: str,
    source: str,
    max_tokens: int,
    host: str,
) -> str:
    options = {
        "temperature": 0,
        "seed": 42,
        "num_predict": max_tokens,
    }
    if profile == "gemma":
        body = ollama_request(
            f"{host.rstrip('/')}/api/chat",
            {
                "model": model_name,
                "stream": False,
                "think": False,
                "keep_alive": "2m",
                "options": options,
                "messages": [
                    {"role": "system", "content": BENCHMARK_SYSTEM_PROMPT},
                    {"role": "user", "content": source},
                ],
            },
        )
        return clean_generation((body.get("message") or {}).get("content", ""))

    if profile == "grmr-g":
        prompt = (
            f"<bos><start_of_turn>text\n{source}<end_of_turn>\n"
            "<start_of_turn>corrected\n"
        )
        stop = ["<end_of_turn>", "<eos>"]
    else:
        prompt = (
            f"<|text_start|>\n{source}<|text_end|>\n"
            "<|corrected_start|>\n"
        )
        stop = ["<|corrected_end|>", "<|endoftext|>"]
    options["stop"] = stop
    payload = {
        "model": model_name,
        "prompt": prompt,
        "raw": True,
        "stream": False,
        "keep_alive": "2m",
        "options": options,
    }
    try:
        body = ollama_request(f"{host.rstrip('/')}/api/generate", payload)
    except RuntimeError as exc:
        if profile != "grmr-q" or "token repeat limit reached" not in str(exc):
            raise
        # Qwen can enter a greedy token loop on a small fraction of inputs.
        # Retry deterministically with the model card's recommended sampler.
        options.update({"temperature": 0.7, "top_p": 0.95, "top_k": 40, "min_p": 0.01})
        body = ollama_request(f"{host.rstrip('/')}/api/generate", payload)
    return clean_generation(body.get("response", ""))


def run_ollama(
    benchmark: Benchmark,
    model_name: str,
    output: Path,
    limit: int,
    max_tokens: int,
    profile: str,
    host: str,
    resume: bool,
) -> None:
    sources = read_lines(benchmark.source)
    if limit:
        sources = sources[:limit]
    unload_other_ollama_models(model_name, host)
    completed = read_lines(output) if resume and output.exists() else []
    if len(completed) > len(sources):
        raise ValueError(
            f"Cannot resume: {output} has more lines than the requested benchmark."
        )
    for index, (source, prediction) in enumerate(zip(sources, completed)):
        if valid_generation(source, prediction):
            continue
        print(
            f"Invalid saved prediction at line {index + 1}; "
            f"regenerating from that point.",
            file=sys.stderr,
            flush=True,
        )
        completed = completed[:index]
        write_lines(output, completed)
        break
    output.parent.mkdir(parents=True, exist_ok=True)
    mode = "a" if completed else "w"
    selected_profile = ollama_profile(model_name, profile)
    started = time.perf_counter()
    with output.open(mode, encoding="utf-8") as handle:
        for index, source in enumerate(
            sources[len(completed) :], start=len(completed) + 1
        ):
            prediction = generate_ollama(
                model_name, selected_profile, source, max_tokens, host
            )
            handle.write(prediction + "\n")
            handle.flush()
            if index % 10 == 0 or index == len(sources):
                elapsed = time.perf_counter() - started
                new_count = index - len(completed)
                print(
                    f"Generated {index}/{len(sources)} "
                    f"({elapsed / new_count:.3f}s/example)",
                    flush=True,
                )
    elapsed = time.perf_counter() - started
    generated = len(sources) - len(completed)
    if generated:
        print(
            f"Wrote {output}; generated {generated} examples in {elapsed:.1f}s "
            f"({elapsed / generated:.3f}s/example)"
        )


def structured_response(
    source: str, model_name: str, host: str, max_tokens: int, system_prompt: str
) -> dict:
    """Requests one edits object, retrying malformed JSON indefinitely."""
    attempt = 0
    while True:
        prompt = (
            system_prompt
            if attempt == 0
            else RECOVERY_SYSTEM_PROMPT
            + f"\nThis is JSON retry {attempt}; verify syntax."
        )
        try:
            raw = generate_openai(source, model_name, host, max_tokens, prompt, "plain")
            return parse_json_response(raw)
        except RuntimeError:
            raise
        except Exception as exc:
            attempt += 1
            print(
                f"WARNING: invalid structured response: {exc}; "
                f"retrying attempt {attempt + 1}.",
                file=sys.stderr,
                flush=True,
            )
            time.sleep(min(30, 2 ** min(attempt - 1, 5)))


def generate_vllm(
    model_name: str,
    profile: str,
    source: str,
    max_tokens: int,
    host: str,
) -> str:
    # A punctuation-only line has no linguistic content to correct. Some chat
    # models represent this valid identity result as an empty completion.
    if not any(character.isalpha() for character in source):
        return source
    common = {
        "model": model_name,
        "temperature": 0,
        "max_tokens": max_tokens,
    }
    if profile == "structured":
        corrections, style = (
            structured_response(source, model_name, host, max_tokens, prompt)
            for prompt in (CORRECTIONS_SYSTEM_PROMPT, STYLE_SYSTEM_PROMPT)
        )
        edits = two_call_edits(corrections, style, source)
        return clean_generation(apply_edits(source, edits))
    if profile == "gemma":
        for attempt in range(3):
            body = ollama_request(
                f"{host.rstrip('/')}/v1/chat/completions",
                {
                    **common,
                    "chat_template_kwargs": {"enable_thinking": False},
                    "messages": [
                        {"role": "system", "content": BENCHMARK_SYSTEM_PROMPT},
                        {"role": "user", "content": source},
                    ],
                },
            )
            content = body["choices"][0]["message"].get("content")
            cleaned = clean_generation(content) if content else ""
            if valid_generation(source, cleaned):
                return cleaned
            print(
                f"WARNING: VLLM returned an invalid correction; retrying "
                f"({attempt + 1}/3).",
                file=sys.stderr,
                flush=True,
            )
            if attempt < 2:
                time.sleep(2**attempt)
        raise RuntimeError("VLLM returned invalid corrections after 3 attempts")

    if profile == "grmr-g":
        prompt = (
            f"<bos><start_of_turn>text\n{source}<end_of_turn>\n"
            "<start_of_turn>corrected\n"
        )
        stop = ["<end_of_turn>", "<eos>"]
    else:
        prompt = (
            f"<|text_start|>\n{source}<|text_end|>\n"
            "<|corrected_start|>\n"
        )
        stop = ["<|corrected_end|>", "<|endoftext|>"]
    for attempt in range(3):
        body = ollama_request(
            f"{host.rstrip('/')}/v1/completions",
            {**common, "prompt": prompt, "stop": stop},
        )
        content = body["choices"][0].get("text")
        cleaned = clean_generation(content) if content else ""
        if valid_generation(source, cleaned):
            return cleaned
        print(
            f"WARNING: VLLM returned an invalid correction; retrying "
            f"({attempt + 1}/3).",
            file=sys.stderr,
            flush=True,
        )
        if attempt < 2:
            time.sleep(2**attempt)
    raise RuntimeError("VLLM returned invalid corrections after 3 attempts")


def run_vllm(
    benchmark: Benchmark,
    model_name: str,
    output: Path,
    limit: int,
    max_tokens: int,
    profile: str,
    host: str,
    resume: bool,
    batch_size: int,
) -> None:
    if batch_size < 1:
        raise ValueError("--batch-size must be at least 1")
    sources = read_lines(benchmark.source)
    if limit:
        sources = sources[:limit]
    completed = read_lines(output) if resume and output.exists() else []
    if len(completed) > len(sources):
        raise ValueError(
            f"Cannot resume: {output} has more lines than the requested benchmark."
        )
    for index, (source, prediction) in enumerate(zip(sources, completed)):
        if valid_generation(source, prediction):
            continue
        print(
            f"Invalid saved prediction at line {index + 1}; "
            f"regenerating from that point.",
            file=sys.stderr,
            flush=True,
        )
        completed = completed[:index]
        write_lines(output, completed)
        break
    output.parent.mkdir(parents=True, exist_ok=True)
    mode = "a" if completed else "w"
    selected_profile = ollama_profile(model_name, profile)
    pending = sources[len(completed) :]
    started = time.perf_counter()
    with (
        output.open(mode, encoding="utf-8") as handle,
        ThreadPoolExecutor(max_workers=batch_size) as executor,
    ):
        for offset in range(0, len(pending), batch_size):
            source_batch = pending[offset : offset + batch_size]
            predictions = executor.map(
                lambda source: generate_vllm(
                    model_name, selected_profile, source, max_tokens, host
                ),
                source_batch,
            )
            for prediction in predictions:
                handle.write(prediction + "\n")
            handle.flush()
            index = len(completed) + offset + len(source_batch)
            if index % 10 < batch_size or index == len(sources):
                elapsed = time.perf_counter() - started
                new_count = index - len(completed)
                print(
                    f"Generated {index}/{len(sources)} "
                    f"({elapsed / new_count:.3f}s/example, batch={batch_size})",
                    flush=True,
                )
    elapsed = time.perf_counter() - started
    generated = len(pending)
    if generated:
        print(
            f"Wrote {output}; generated {generated} examples in {elapsed:.1f}s "
            f"({elapsed / generated:.3f}s/example, batch={batch_size})"
        )


def default_output(benchmark: str, model: str) -> Path:
    model_slug = re.sub(r"[^A-Za-z0-9._-]+", "-", model).strip("-")
    return Path("runs/benchmarks") / f"{benchmark}-{model_slug}.txt"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    subparsers = parser.add_subparsers(dest="command", required=True)

    prepare_parser = subparsers.add_parser("prepare", help="Download benchmark data")
    prepare_parser.add_argument("benchmarks", nargs="+", choices=(*BENCHMARKS, "all"))

    list_parser = subparsers.add_parser("list", help="List prepared input paths")
    list_parser.add_argument("benchmarks", nargs="*", choices=BENCHMARKS)

    score_parser = subparsers.add_parser("score", help="Score a prediction file")
    score_parser.add_argument("benchmark", choices=BENCHMARKS)
    score_parser.add_argument("predictions", type=Path)

    run_parser = subparsers.add_parser(
        "run", help="Run a model and score its predictions"
    )
    run_parser.add_argument("benchmark", choices=BENCHMARKS)
    run_parser.add_argument("--model", required=True)
    run_parser.add_argument(
        "--backend",
        choices=["mlx", "ollama", "vllm-mlx", "transformers-t5"],
        default="mlx",
    )
    run_parser.add_argument(
        "--profile",
        choices=["auto", "gemma", "structured", "grmr-g", "grmr-q"],
        default="auto",
        help="Prompt format for Ollama and VLLM-MLX models.",
    )
    run_parser.add_argument(
        "--ollama-host", default="http://127.0.0.1:11434"
    )
    run_parser.add_argument("--vllm-host", default="http://127.0.0.1:8000")
    run_parser.add_argument(
        "--batch-size",
        type=int,
        default=1,
        help="Concurrent VLLM-MLX requests.",
    )
    run_parser.add_argument("--output", type=Path)
    run_parser.add_argument("--limit", type=int, default=0)
    run_parser.add_argument("--max-tokens", type=int, default=512)
    run_parser.add_argument(
        "--resume", action="store_true", help="Continue an existing prediction file."
    )
    return parser


def main() -> int:
    args = build_parser().parse_args()
    root: Path = args.root
    if args.command == "prepare":
        names = BENCHMARKS if "all" in args.benchmarks else args.benchmarks
        for name in names:
            benchmark = prepare(name, root)
            print(f"{name}: {benchmark.source}")
        return 0

    if args.command == "list":
        names = args.benchmarks or BENCHMARKS
        for name in names:
            benchmark = prepare(name, root)
            print(f"{name}\t{benchmark.source}\t{benchmark.scorer}")
        return 0

    benchmark = prepare(args.benchmark, root)
    if args.command == "score":
        score(benchmark, args.predictions, root)
        return 0

    output = args.output or default_output(args.benchmark, args.model)
    if args.backend == "ollama":
        run_ollama(
            benchmark,
            args.model,
            output,
            args.limit,
            args.max_tokens,
            args.profile,
            args.ollama_host,
            args.resume,
        )
    elif args.backend == "vllm-mlx":
        run_vllm(
            benchmark,
            args.model,
            output,
            args.limit,
            args.max_tokens,
            args.profile,
            args.vllm_host,
            args.resume,
            args.batch_size,
        )
    elif args.backend == "transformers-t5":
        run_transformers_t5(
            benchmark,
            args.model,
            output,
            args.limit,
            args.max_tokens,
            args.resume,
            args.batch_size,
        )
    else:
        if args.resume:
            raise ValueError(
                "--resume is supported by Ollama, VLLM-MLX, and Transformers T5."
            )
        run_mlx(benchmark, args.model, output, args.limit, args.max_tokens)
    score(benchmark, output, root)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
