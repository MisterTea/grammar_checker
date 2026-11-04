"""Runs the joint benchmark through one platform's production request path.

- ``macos``: the macOS app's llama-server request (`LlamaServerRuntime.swift`):
  system and user turns, greedy, `response_format: json_object`, no
  reasoning. The grammar pass is the app's rewrite and follow-up check
  (`grammar_rewrite.py`; run with ``uv run --with pyobjc-framework-Cocoa``
  for the macOS spelling checker).
  Android emulator builds send the other passes' request
  (`HostLlamaGrammarChecker.kt`).

- ``plain``: the same request without JSON mode, for runtimes that lack it
  (the Windows Phi Silica API; Phi-3.5 GGUFs, whose tokenizer breaks
  llama-server's JSON grammar).
- ``apple``: the macOS on-device Foundation Models LLM, through
  ``build/apple-fm`` (``batch_checker/apple_fm/main.swift``); ``--host`` is
  the binary's path. ``apple-guided`` constrains replies to the edit schema
  with guided generation, since the model has no JSON mode.

iOS runs its own Swift runtime; see ``ios/scripts/run_benchmark.sh``. Every
platform writes ``corrections.jsonl`` and ``style.jsonl`` rows (``id``,
``raw``, ``error``) for ``benchmark_joint.py combine``.

    uv run python batch_checker/run_platform_joint.py macos \\
      runs/joint-search/litert/validation/examples-100.jsonl runs/platforms/macos
"""

import argparse
import functools
import json
import select
import subprocess
import threading
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

PROMPTS = Path(__file__).parent / "prompts"
PASSES = {
    "corrections": PROMPTS / "e2b_corrections.txt",
    "grammar": PROMPTS / "e2b_grammar.txt",
    "punctuation": PROMPTS / "e2b_punctuation.txt",
    "spelling": PROMPTS / "e2b_spelling.txt",
    "style": PROMPTS / "e2b_style.txt",
}
DEFAULT_PASSES = ("corrections", "style")


def post(url: str, body: dict) -> dict:
    request = urllib.request.Request(
        url, json.dumps(body).encode(), {"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=600) as response:
        return json.load(response)


_spelling_lock = threading.Lock()


def _misspelled(word: str) -> bool:
    import grammar_rewrite

    with _spelling_lock:
        return grammar_rewrite.native_misspelled(word)


def macos(host: str, system: str, user: str, json_mode: bool = True) -> str:
    if system == PASSES["grammar"].read_text(encoding="utf-8").strip():
        import grammar_rewrite

        complete = functools.partial(post, f"{host}/v1/chat/completions")
        return grammar_rewrite.check(user.removeprefix("Analyze this text:\n"), complete, _misspelled)
    body = {
        "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": user},
        ],
        "temperature": 0,
        "max_tokens": 256 if "professional copy editor" in system else 160,
        "chat_template_kwargs": {"enable_thinking": False},
    }
    if json_mode:
        body["response_format"] = {"type": "json_object"}
    return post(f"{host}/v1/chat/completions", body)["choices"][0]["message"]["content"]


class PermanentError(Exception):
    """A failure that retrying cannot fix, such as a guardrail refusal."""


_workers = threading.local()


APPLE_TIMEOUT_S = 90


def apple(binary: str, system: str, user: str, flags: tuple[str, ...] = ()) -> str:
    # The on-device model occasionally never answers; a fresh process recovers.
    for attempt in range(2):
        process = getattr(_workers, "process", None)
        if process is None or process.poll() is not None:
            process = _workers.process = subprocess.Popen(
                [binary, *flags], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                text=True, encoding="utf-8",
            )
        process.stdin.write(json.dumps({"system": system, "user": user}) + "\n")
        process.stdin.flush()
        if select.select([process.stdout], [], [], APPLE_TIMEOUT_S)[0]:
            break
        process.kill()
        process.wait()
        _workers.process = None
    else:
        raise PermanentError(f"no reply within {APPLE_TIMEOUT_S}s, twice")
    line = process.stdout.readline()
    if not line:
        raise RuntimeError(f"{binary} exited with {process.wait()}")
    reply = json.loads(line)
    if reply.get("error"):
        raise (PermanentError if reply["permanent"] else RuntimeError)(reply["error"])
    return reply["raw"]


PLATFORMS = {
    "macos": (macos, "http://127.0.0.1:39281"),
    "plain": (functools.partial(macos, json_mode=False), "http://127.0.0.1:39281"),
    "apple": (apple, str(Path(__file__).parents[1] / "build/apple-fm")),
    "apple-guided": (
        functools.partial(apple, flags=("--guided",)),
        str(Path(__file__).parents[1] / "build/apple-fm"),
    ),
    "apple-lean": (
        functools.partial(apple, flags=("--guided", "--lean")),
        str(Path(__file__).parents[1] / "build/apple-fm"),
    ),
    "apple-rewrite": (
        functools.partial(apple, flags=("--guided", "--rewrite")),
        str(Path(__file__).parents[1] / "build/apple-fm"),
    ),
}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=PLATFORMS)
    parser.add_argument("examples", type=Path)
    parser.add_argument("output_dir", type=Path)
    parser.add_argument("--host")
    parser.add_argument(
        "--workers", type=int, default=1,
        help="Concurrent requests; match the server's --parallel slots.",
    )
    parser.add_argument(
        "--corrections-prompt", type=Path, default=PASSES["corrections"],
        help="System prompt for the corrections pass (candidate search).",
    )
    parser.add_argument(
        "--style-prompt", type=Path, default=PASSES["style"],
        help="System prompt for the style pass (candidate search).",
    )
    parser.add_argument(
        "--passes", nargs="+", choices=PASSES, default=list(DEFAULT_PASSES),
        help="Run only these passes, e.g. style against saved corrections.",
    )
    args = parser.parse_args()

    generate, default_host = PLATFORMS[args.platform]
    host = args.host or default_host
    examples = [json.loads(line) for line in args.examples.open(encoding="utf-8")]
    args.output_dir.mkdir(parents=True, exist_ok=True)
    started = time.time()
    prompts = {
        **PASSES,
        "corrections": args.corrections_prompt,
        "style": args.style_prompt,
    }
    for name in args.passes:
        prompt_file = prompts[name]
        system = prompt_file.read_text(encoding="utf-8").strip()
        output = args.output_dir / f"{name}.jsonl"
        done = set()
        if output.exists():
            done = {json.loads(line)["id"] for line in output.open(encoding="utf-8")}
        pending = [example for example in examples if example["id"] not in done]

        def run(example: dict) -> dict:
            row = {
                "id": example["id"],
                "raw": "",
                "error": None,
                "latency_ms": None,
            }
            request_started = time.perf_counter()
            for attempt in range(8):
                try:
                    row["raw"] = generate(host, system, f"Analyze this text:\n{example['source']}")
                    row["error"] = None
                    row["latency_ms"] = round(
                        (time.perf_counter() - request_started) * 1000,
                        3,
                    )
                    break
                except PermanentError as error:
                    row["error"] = f"{type(error).__name__}: {error}"
                    row["latency_ms"] = round(
                        (time.perf_counter() - request_started) * 1000,
                        3,
                    )
                    break
                except Exception as error:  # recorded and scored as an empty result
                    row["error"] = f"{type(error).__name__}: {error}"
                    time.sleep(min(60, 2 ** attempt))
            return row

        with output.open("a", encoding="utf-8") as handle, \
                ThreadPoolExecutor(args.workers) as pool:
            for index, row in enumerate(pool.map(run, pending), len(done) + 1):
                handle.write(json.dumps(row, ensure_ascii=False) + "\n")
                handle.flush()
                if index % 50 == 0:
                    print(f"{name} {index}/{len(examples)} {time.time() - started:.0f}s", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
