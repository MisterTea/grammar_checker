# Grammar Checker

Local grammar-correction experiments and Android/iOS clients backed by small
language models.

Android, iOS, and macOS use the same conservative structured prompt for
spelling, grammar, and material style suggestions. Android runs the Gemma 4
E2B `.litertlm` model with LiteRT-LM in its own process (AICore only serves
the app in front, so the overlay could not use it), while iOS and macOS run
the Gemma 4 E2B GGUF with llama.cpp. See [Gemma 4 E2B](#gemma-4-e2b) for why
E2B replaced E4B.

## macOS client

The native menu-bar client under [`macos/`](macos/) checks supported focused
fields in macOS apps, Chrome, Brave, and Firefox through Accessibility APIs. It
uses a verified first-run Gemma 4 E2B GGUF download and local llama.cpp
inference, displays red correction and yellow style underlines, launches at
login, and unloads the model when disabled. See [`macos/README.md`](macos/README.md)
for permissions, build instructions, limitations, tests, and demo recording.

## Windows client

The Rust tray app under [`windows/`](windows/) brings the macOS client to
Windows. It reads focused fields through UI Automation, uses the Windows spell
checker, and runs the same model with a bundled llama.cpp server. The model
download, prompts, grammar rewrite check, and underlines all match macOS. See
[`windows/README.md`](windows/README.md).

## Tests

```bash
scripts/run_all_tests.sh                 # every platform, scripted model
scripts/run_all_tests.sh --live ios      # add the real-model tests; pick platforms
```

Each platform also has its own runner that prints per-file line coverage
(`scripts/coverage_report.py`):

| Runner | Runs |
|---|---|
| `macos/scripts/run_tests.sh` | Unit tests |
| `macos/scripts/run_system_tests.sh` | The app driven through Accessibility over a fixture app |
| `ios/scripts/run_tests.sh` | Unit tests plus UI tests of the host app and keyboard in a simulator |
| `ios/scripts/run_e2e.sh` | Real-model UI and runtime tests |
| `android/scripts/run_tests.sh` | JVM unit tests plus instrumented system tests; boots an emulator if needed |
| `cd windows && cargo test` | Windows checking pipeline, coordinator, and model manager (also runs on macOS) |
| `windows` job in `.github/workflows/ci.yml` | The Windows app driven through Notepad with real input |

Unit tests run each client's checking logic against a fake model and fake OS
services. System tests run the real app with a scripted model, which answers
instantly with canned edits and can hold the style pass or fail on request.
They cover:

- corrections shown before the style pass finishes
- apply and recheck
- skip or dismiss
- keeping untouched suggestions while the user types
- errors and recovery
- focus changes

The scripted model is installed on macOS through `GRAMMAR_CHECKER_SCRIPT`, on
iOS through the `E2E_SCRIPT` launch environment variable, and on Android
through `GrammarCheckerEngines.factory`. The Android system tests use a
debug-only fixture activity (`OverlayFixtureActivity`) with two text fields.
The Python tests include `test_prompt_parity.py`, which keeps the three apps'
prompts identical.

## Live model tests

Both mobile tests type `Their going to the libary tomorow.`, check that corrections
appear before the style pass finishes, and apply them.

All three platforms run the same Gemma 4 E2B GGUF (`gemma-4-E2B-it-Q4_K_M`)
with the macOS app's system and user turns and greedy decoding.

iOS runs the model in-process with llama.cpp built from the macOS
llama-server's pinned commit (`ios/scripts/bootstrap_llama.sh`). The test
script reuses the macOS app's downloaded GGUF:

```bash
ios/scripts/run_e2e.sh
```

Android drives the accessibility overlay and its ✓ button. LiteRT-LM can't run
the model in an emulator on Apple Silicon (no OpenCL for the GPU, and the CPU
path hits an illegal instruction), so debug builds running in an emulator
send the macOS app's exact request to its llama-server at
`http://10.0.2.2:39281`, so results match macOS.
Open the macOS app, or start the same server without it:

```bash
android/scripts/start_host_llama.sh
android/scripts/run_tests.sh --live
```

### Cross-platform benchmark

Each platform's production request path on the 400-example joint validation
set (100 per class):

```bash
E=runs/joint-search/litert/validation/examples-100.jsonl
uv run python batch_checker/run_platform_joint.py macos $E runs/platforms/macos
ios/scripts/run_benchmark.sh $E runs/platforms/ios
uv run python batch_checker/benchmark_joint.py combine validation \
  runs/platforms/ios/corrections.jsonl runs/platforms/ios/style.jsonl --per-class 100
```

`run_benchmark.sh` compiles the iOS app's shared Swift inference code for
macOS (Metal, as on iPhone); the simulator's CPU path is too slow for 800 calls.

| Platform | Macro F0.5 | Grammar | Spelling | Style | Clean FPR |
|---|---:|---:|---:|---:|---:|
| macOS (llama-server) | 0.524 | 0.616 | 0.810 | 0.147 | 6.0% |
| iOS (in-process llama.cpp) | 0.524 | 0.616 | 0.810 | 0.147 | 6.0% |
| Android emulator (host llama-server) | 0.524 | 0.616 | 0.810 | 0.147 | 6.0% |

Android emulator builds send the macOS request to the same server, so their
responses are the macOS responses. iOS proposes the same edits as macOS on
93–95% of inputs; the differences are near-ties in wording and span. An earlier
Ollama-backed emulator engine matched on only 58–71% (macro F0.5 0.528),
because Ollama cannot apply llama-server's JSON grammar.

## Standard benchmarks

`batch_checker/benchmark_gec.py` downloads public benchmark data, runs an MLX,
Ollama, or VLLM-MLX model, and applies each benchmark's local scorer.

| Name | Focus | Test size | Metric |
| --- | --- | ---: | --- |
| `c4-500` | Existing project correction sample | 500 | Exact match, LanguageTool |
| `conll14` | Learner grammar correction | 1,312 | Official MaxMatch F0.5 |
| `jfleg` | Grammaticality and fluency | 747 | Official GLEU |
| `cweb-g` | General website text, low error density | 3,981 | ERRANT F0.5 |
| `cweb-s` | Sponsored/professional websites, low error density | 2,864 | ERRANT F0.5 |
| `bea60k` | Context-sensitive spelling correction | 63,044 | Normalized exact match, character error reduction, token recovery |

Prepare all datasets and scorers:

```bash
uv run python batch_checker/benchmark_gec.py prepare all
uv run python -m spacy download en_core_web_sm
```

Run and score an MLX model:

```bash
uv run python batch_checker/benchmark_gec.py run conll14 \
  --model models/gemma-4-E2B-highacc-fused
```

Run a deterministic Ollama model with automatic Gemma/GRMR prompt selection:

```bash
uv run python batch_checker/benchmark_gec.py run conll14 \
  --backend ollama --model gemma4:e2b --resume
```

Run the four local 4-bit checkpoints through VLLM-MLX:

```bash
uv run python batch_checker/run_vllm_matrix.py \
  --batch-size 47 --max-examples 5000 --resume
```

The matrix runner starts and stops each server sequentially, so only one model
is resident at a time. A 200-word/128-output-token stress test measured 15.98 GB
at batch 48 on GRMR-V3-Q4B; batch 47 is the configured ceiling to preserve a
small margin below 16 GB. Results are written to
`runs/benchmarks/vllm-matrix/`. Benchmarks larger than 5,000 examples use the
same deterministic 5,000-example prefix for every model. Request failures and
empty generations are retried; if a run still fails, the server is restarted
and generation resumes from the last flushed prediction.

### Standard benchmark results

Full test sets, except BEA-60K, which uses the first 5,000 examples. All
entries were run locally with the same scorers:

| Model/configuration | Params | CoNLL-14 F0.5 | JFLEG GLEU | CWEB-G F0.5 | CWEB-S F0.5 | BEA-60K word correction | BEA-60K exact match |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Gemma 4 E4B, previous joint prompt (MLX; see joint-results caveat) | 4B effective | 0.1096 | 0.4245 | 0.0462 | 0.0228 | 32.23% | 28.66% |
| Gemma 4 E4B, two-call app pipeline (GGUF Q4_K_M) | 4B effective | 0.3885 | 0.5121 | 0.2145 | 0.1498 | 70.92% | **60.20%** |
| Gemma 4 E4B, correction-only rewrite prompt | 4B effective | 0.5725 | 0.6475 | **0.2744** | **0.2346** | **87.92%** | 42.64% |
| Unbabel `gec-t5_small` (`gec: ` prefix) | 60M | **0.5828** | 0.5971 | 0.2496 | 0.1789 | 77.40% | 52.48% |
| vennify `t5-base-grammar-correction` (`grammar: ` prefix) | 220M | 0.5133 | **0.6671** | 0.2565 | 0.2019 | 57.55% | 36.76% |

The previous joint prompt returned at most two conservative, high-confidence
span edits per request so the apps could show underlines with a low clean-text
false-positive rate. Standard GEC benchmarks reward full rewrites, so its low
recall (CoNLL-14 precision 0.2857, recall 0.0316) dominates these scores; it is
not a like-for-like replacement for a rewrite model on these metrics. The
shipped two-call pipeline (see joint results) has no edit limit. Word
correction is measured only over token-aligned examples, so compare it together
with exact match.

For external reference only (published, not reproduced here): GECToR reports
CoNLL-14 F0.5 of 63.0 to 65.3 depending on the encoder, and the
`gec-t5_small` model card reports about 60.5 to 60.7. Grammarly's commonly cited CoNLL-style figures use a
100-sentence sample and are not comparable to the full test set.

Use `--limit 20` for a smoke test. Partial scores are explicitly marked and
must not be compared with published full-test scores.

To score predictions produced by another backend, write exactly one correction
per line in source order:

```bash
uv run python batch_checker/benchmark_gec.py list
uv run python batch_checker/benchmark_gec.py score jfleg predictions.txt
```

BEA-2019 is intentionally excluded because its official test references are
blind and local test-set scoring is unavailable. Benchmark data is downloaded
under the ignored `datasets/` directory. CWEB and JFLEG are licensed
CC BY-NC-SA; review the upstream licenses before non-research use.

## Style-suggestion benchmarks

`batch_checker/benchmark_style.py` measures whether the assistant proposes a
material clarity, coherence, or concision improvement while leaving polished
text alone. `style-core` combines Concise-Lite with IteraTeR clarity and
coherence examples. It balances source sentences that should receive a yellow
suggestion with polished references that should not.

Prepare and inspect the public data:

```bash
uv run python batch_checker/benchmark_style.py prepare style-core
uv run python batch_checker/benchmark_style.py list style-core
```

Run against the macOS app's llama.cpp server:

```bash
macos/Resources/Tools/llama-server \
  --model "$HOME/Library/Application Support/GrammarChecker/gemma-4-E4B-it-Q4_K_M.gguf" \
  --host 127.0.0.1 --port 8000

uv run python batch_checker/benchmark_style.py run style-core \
  --backend openai --host http://127.0.0.1:8000 \
  --model gemma-4-E4B-it-Q4_K_M.gguf --limit 40
```

Or use Ollama with `--backend ollama --model MODEL`. Each run writes structured
JSONL predictions and a JSON report under `runs/style-benchmarks/`. Re-score a
saved run with:

```bash
uv run python batch_checker/benchmark_style.py score style-core \
  runs/style-benchmarks/style-core-*.jsonl
```

The primary metrics are suggestion precision/recall/F0.5 and polished-text
false-positive rate. Yellow recall and category error rate check that genuine
style changes are classified as yellow suggestions. Span F0.5, SARI, exact
match, and compression ratio describe edit and rewrite quality. A small
`--limit` run is only a smoke test.

### Style benchmark results

Full `style-core` results (5,643 examples):

| Model/configuration | Suggestion F0.5 | Precision | Recall | No-edit accuracy | SARI |
| --- | ---: | ---: | ---: | ---: | ---: |
| Gemma 4 E4B, optimized v2 prompt + plain input | **0.3578** | 36.76% | **32.33%** | 71.15% | **0.3608** |
| Gemma 4 E4B, two-call app pipeline (GGUF Q4_K_M) | 0.2434 | 40.18% | 9.44% | 92.71% | 0.3165 |
| Gemma 4 E4B, previous joint prompt | 0.1501 | 38.53% | 4.36% | 96.39% | 0.3000 |
| Gemma 4 E2B, baseline prompt | 0.3386 | 38.12% | 23.40% | 80.30% | 0.3441 |
| Gemma 4 E4B, baseline prompt | 0.0672 | **39.47%** | 1.56% | **98.76%** | 0.2935 |
| GRMR-V3-G4B | 0.0000 | — | 0.00% | 100.00% | 0.2885 |

The two-call row sends the macOS app's exact corrections and style requests
and merges them as the apps do
(`batch_checker/run_platform_joint.py`, then
`batch_checker/score_style_two_call.py style-core RUN_DIR`). Suggestion
metrics count any accepted edit; 54% of its true-positive suggestions are
spelling or grammar edits rather than yellow style edits (yellow style recall
4.31%).

Six style-prompt rewrites (`batch_checker/prompts/style_candidates/`) and a
filter grid (`batch_checker/tune_style_gate.py`) did not beat the shipped
style prompt at no more than 5% clean false positives. E4B proposes style
edits at the same rate on Concise-Lite sources and their polished references,
so no confidence threshold or size rule separates them; for example, a "must
shorten" rule gave validation style F0.5 0.114 at 5.0% clean FPR (shipped:
0.147 at 6.0%) and lower style-core F0.5 (0.2416). The shipped prompt and
filters are unchanged.

A third, verifier call (`batch_checker/verify_style.py`) that asks E4B to
approve each proposed style edit, scored by its P(yes), did not help either.
It raised search-split style F0.5 at no more than 5% clean FPR from 0.089 to
0.162, but on validation the best feasible setting was 0.089, and it approved
edits on polished and wordy sentences at similar rates (8/43 vs 9/34). A
pairwise "which version would an editor publish" verifier did worse.

Gating style edits on E4B's own 1-5 ratings (`batch_checker/score_style.py`,
`batch_checker/tune_score_gate.py`; clarity, conciseness, informativeness,
plausibility, faithfulness, fluency, read as expected values from token
probabilities) also failed: every rating's AUC for wordy versus polished
Concise-Lite sentences is 0.45-0.54, and the best gate at no more than 5%
clean FPR reached style F0.5 0.078 on the search split. On 100 wordy/polished
pairs E4B rates the wordy original more informative 67 times, which suggests
many Concise-Lite rewrites drop information rather than only redundancy.

A manual audit of 100 random Concise-Lite test pairs found the reference
clearly better in 14, only marginally different in 39, and worse in 47
(ungrammatical, missing information, or changed meaning), so Concise-Lite is
no longer used to select style prompts. It is replaced by `style-tone`.

### Tone benchmark (`style-tone`)

`style-tone` checks two kinds of style suggestion with human-rated data that
can be downloaded without an access request:

- politeness: requests from the Stanford Politeness Corpus (Wikipedia and
  Stack Exchange, five annotators each). A normalized score of -1.2 or lower
  needs a suggestion; +1.0 or higher does not.
- formality: Pavlick and Tetreault (2016) sentence formality ratings. A score
  of -1.5 or lower needs a suggestion; +1.2 or higher does not. News is
  excluded.

Texts under six words or containing URLs are skipped. Each type has 400
positives and 400 negatives, split evenly into `dev` (prompt work) and `test`.
In a spot check about 95% of negatives were well-toned, and about 20% of
politeness positives were neutral questions rather than rude ones.

```bash
mkdir -p datasets/raw-style && cd datasets/raw-style
for split in train test; do
  curl -L -o "pavlick-$split.csv" \
    "https://huggingface.co/datasets/osyvokon/pavlick-formality-scores/resolve/main/$split.csv"
done
for corpus in wikipedia stack-exchange; do
  curl -L -o "$corpus.zip" \
    "https://zissou.infosci.cornell.edu/convokit/datasets/$corpus-politeness-corpus/$corpus-politeness-corpus.zip"
  unzip -o "$corpus.zip"
done
cd ../..
uv run python batch_checker/build_tone_benchmark.py

uv run python batch_checker/run_platform_joint.py macos \
  datasets/style-benchmarks/style-tone/dev.jsonl runs/style-tone/dev \
  --style-prompt batch_checker/prompts/style_candidates/t2_tone.txt \
  --host http://127.0.0.1:8002 --workers 8
uv run python batch_checker/score_tone.py \
  datasets/style-benchmarks/style-tone/dev.jsonl runs/style-tone/dev
```

A hit is a shown yellow style edit on a positive; spelling and grammar fixes
do not count. Test results for the two-call pipeline (400 examples per type):

| Style prompt | Style threshold | Formality F0.5 | Politeness F0.5 | Overall F0.5 | Precision | Recall | FPR |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Shipped `e4b_style.txt` (concision) | 0.90 | 0.131 | 0.137 | 0.134 | 38% | 4% | 6.2% |
| Tone prompt `t2_tone.txt` | 0.90 | 0.663 | 0.791 | 0.739 | 86% | 47% | 7.5% |
| **Tone prompt `t2_tone.txt` (shipped as `e4b_style.txt`)** | **0.95** | 0.491 | 0.746 | **0.648** | **96%** | 28% | **1.2%** |

The first tone prompt (`t1_tone.txt`) rewrote ordinary questions as "Could
you..." and flagged 17.5% of polite dev requests at 0.95; telling the model
that direct questions, greetings, and emoticons are fine fixed most of that.
E4B reports only a few confidence values (mostly 0.90 and 0.95), so 0.95 is the
only useful stricter threshold. Asking for 0.98 on clear slang or rudeness and
0.90 on mild cases (`t3_tone.txt`) reached test F0.5 0.704 at 0.90 (formality
recall 24%), but its 5.2% FPR (politeness 7.5%) misses the 5% target; at 0.95
it scored 0.619.

GRMR-V3-G4B produced no valid structured edit responses. GRMR-V3-Q4B's
correction-only chat template rejects system messages, and the T5 grammar
checkpoint does not implement the structured edit contract; those models are
not suitable for this benchmark interface.

The optimized E4B configuration uses
`batch_checker/prompts/style_e4b_v2.txt`, direct-text input, and no additional
score-tuned filtering:

```bash
uv run python batch_checker/run_style_matrix.py \
  --models gemma4-e4b \
  --input-format plain \
  --system-prompt-file batch_checker/prompts/style_e4b_v2.txt \
  --output-root runs/style-benchmarks/final/e4b-v2-plain-v050
```

### Joint prompt-search results

The joint benchmark combines spelling, grammar, style, and polished controls.
Source/reference pairs remain in the same deterministic split, and prompt
selection uses search and validation data before one held-out test run.

The apps check each chunk with two model calls and no limit on the number of
edits:

1. `batch_checker/prompts/e4b_corrections.txt` asks the model to name the
   broken rule in `rationale` before writing each `replacement`. Only its
   spelling and grammar edits are kept.
2. `batch_checker/prompts/e4b_style.txt` is the tone prompt selected on
   `style-tone` (rude, dismissive, or unprofessionally casual wording). Only
   its style edits are kept, and corrections win where edits overlap.

E4B's acceptance thresholds were 0.82 for spelling, 0.95 for grammar, and 0.95
for style (see [Gemma 4 E2B](#gemma-4-e2b) for the shipped model). The joint
results below were measured with the earlier concision style
prompt at 0.90. With the tone prompt at 0.95, style edits add no clean false
positives on the search (200 controls) or test (100 controls) splits: clean
FPR stays at the corrections-only 1.0% and 8.0%. The prompt finds almost none
of the joint benchmark's Concise-Lite concision edits. Run one prompt against the shipped GGUF model and the macOS app's
llama.cpp build (the default runtime), then score two runs as one pipeline:

```bash
uv run python batch_checker/run_joint_candidate.py \
  batch_checker/prompts/e4b_corrections.txt --split validation \
  --per-class 200 --batch-size 8 --port 8002 \
  --output-root runs/joint-search/gguf/corrections-validation
uv run python batch_checker/run_joint_candidate.py \
  batch_checker/prompts/e4b_style.txt --split validation \
  --per-class 200 --batch-size 8 --port 8002 \
  --output-root runs/joint-search/gguf/style-validation
uv run python batch_checker/benchmark_joint.py combine validation \
  runs/joint-search/gguf/corrections-validation/predictions.jsonl \
  runs/joint-search/gguf/style-validation/predictions.jsonl --per-class 200
```

The MLX Gemma 4 E4B checkpoints (mxfp4 and 4-bit) are not used for prompt
selection: they often emit malformed keys such as `""source"`, which the scorer
drops as abstentions. That hid about 40% of responses, including most false
positives, so earlier MLX-based joint results overstated precision.

Validation uses 800 examples (200 per class) and test uses 1,000 (250 per
class). On the GGUF model:

| Configuration | Split | Macro F0.5 | Spelling F0.5 | Grammar F0.5 | Style F0.5 | Clean FPR |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Previous single prompt, at most two edits | Validation | 0.5064 | 0.708 | 0.579 | 0.232 | 8.50% |
| Rule-first prompt alone, style included | Validation | 0.6443 | 0.826 | 0.632 | 0.474 | 23.50% |
| **Shipped two calls** | Validation | **0.5535** | 0.826 | 0.632 | 0.202 | **8.00%** |
| Previous single prompt, at most two edits | Test | 0.4476 | 0.715 | 0.503 | 0.124 | 8.80% |
| Rule-first prompt alone, style included | Test | 0.5993 | 0.818 | 0.607 | 0.373 | 30.00% |
| **Shipped two calls** | Test | **0.5126** | 0.818 | 0.607 | 0.113 | **8.40%** |

Naming the rule first raises spelling recall from 0.47 to 0.79 and grammar
recall from 0.46 to 0.66 on validation without losing precision, but it also
proposes many more style edits, most of them on polished text. Removing the
edit limit alone changed neither accuracy nor false positives, because most
examples have one error. Style-only prompts, rules requiring style edits to
delete words, a verifier call for style edits, agreement between prompts, and
lower style-confidence anchors all left the clean FPR at 13% to 49%: the model
rates nearly every style edit 0.90, so confidence cannot separate them.

No tested configuration meets the 5% clean-FPR target with style suggestions
on; with style off, the corrections prompt reaches 5.6% on test (macro F0.5
0.4749). Part of the measured FPR is label noise: some polished controls are
corrected versions of error examples and still contain wordiness or typos, and
the model proposes the same edits there. Each run needs at least 200 controls,
since one false positive moves the rate by 0.5 points. On macOS the calls run
in sequence, about 1.6 s each for a short sentence, and spelling and grammar
underlines appear before the style call finishes.

### Gemma 4 E2B

The apps now run Gemma 4 E2B (`gemma-4-E2B-it-Q4_K_M`, and
`gemma-4-E2B-it.litertlm` on Android) with their own prompts, `batch_checker/prompts/e2b_corrections.txt`
and `e2b_style.txt`; `test_prompt_parity.py` checks the app copies against
them. The E4B prompts remain in `e4b_corrections.txt` and `e4b_style.txt`.

- The corrections prompt adds four examples, including two correct sentences
  that E2B used to "fix". Thresholds are 0.98 for spelling and 0.95 for
  grammar; E2B rates almost every grammar edit 0.98, so thresholds alone
  cannot separate good edits from bad ones.
- The style pass uses the E4B tone prompt at 0.90, because E2B rates nearly
  every tone edit exactly 0.90.

Held-out results (joint test: 400 examples, 100 per class; tone test: 800):

| | E4B, E4B prompts | E2B, E4B prompts | **E2B, E2B prompts** |
| --- | ---: | ---: | ---: |
| Spelling F0.5 | 0.781 | 0.727 | 0.769 |
| Grammar F0.5 (P / R) | 0.589 (0.57 / 0.66) | 0.537 (0.52 / 0.64) | **0.774 (0.80 / 0.70)** |
| Joint clean FPR | 8.0% | 28.0% | **4.0%** |
| Tone F0.5 (P / R) | **0.648 (96% / 28%)** | 0.012 | 0.583 (85% / 26%) |
| Tone FPR | **1.2%** | 0% | 4.5% |
| Median latency, both calls (macOS) | 1.75 s | | **0.94 s** |

The search covered seven corrections prompts and three tone prompts
(`batch_checker/prompts/e2b_candidates/`). The few-shot tone variants found more
tone problems but flagged 6.5–9.5% of well-toned sentences. On the joint
validation split the 0.90 style pass raises clean FPR from 5.0% to 9.5%: E2B
makes hedged tone edits ("slightly harsh") on neutral, literary, or quoted
text.

BEA-60K corrected references are not used as polished controls because they
can retain unrelated grammar errors.

### Hybrid macOS accuracy and latency

The macOS app uses a staged pipeline:

1. `NSSpellChecker` returns dictionary-aware spelling corrections immediately
   and suppresses the word still being typed.
2. Gemma E2B runs grammar and punctuation concurrently in two llama.cpp slots.
3. The yellow tone/style pass starts only after correction feedback is shown.

E2B remains the selected grammar provider for this release. The repository's
held-out app benchmark measures E2B grammar F0.5 at 0.774 with 4% joint clean
false positives, versus 0.589 and 8% for E4B. The specialized 60M T5 model is
still a useful rewrite baseline (CoNLL-14 F0.5 0.5828), and
`batch_checker/run_gector_matrix.py` provides a persistent JSON-lines adapter
for PyTorch, ONNX, or Core ML GECToR implementations. Neither replaces E2B in
the app until it is measured on the same short-text controls with exact spans,
target-Mac p95 latency, and a redistributable runtime/model license.

The production-path bakeoff also ran 400 balanced validation examples for
accuracy and 100 for target-Mac latency. With correction output capped at 160
tokens, E2B grammar measured F0.5 0.504 (precision 0.468, recall 0.730) and 5%
clean FPR on the larger control set. On the latency subset, grammar p50/p95 was
0.401/2.816 seconds and punctuation was 0.404/2.719 seconds. The GGUF is
3.107 GB and the two-slot llama.cpp process used about 3.47 GB RSS. These
short-text structured-edit scores are not interchangeable with the full
rewrite scores above.

Record category accuracy, request latency, model size, and live server memory:

```bash
uv run python batch_checker/report_hybrid_baseline.py \
  runs/joint-search/litert/validation/examples-100.jsonl RUN_DIRECTORY \
  --model "$HOME/Library/Application Support/GrammarChecker/gemma-4-E2B-it-Q4_K_M.gguf" \
  --pid LLAMA_SERVER_PID --output runs/hybrid-bakeoff/baseline.json

uv run python batch_checker/score_hybrid_run.py \
  EXAMPLES_JSONL RUN_DIRECTORY --output RUN_DIRECTORY/report.json
```

Every platform benchmark row now records `latency_ms`. Candidate selection is
gate-first—local measurement, p95 at most three seconds, clean FPR at most 5%,
and model size at most 5 GB—then chooses the highest grammar F0.5:

```bash
uv run python batch_checker/select_grammar_candidate.py candidates.json
```

Diffusion language models are not currently a release candidate: available
speed results depend on large NVIDIA deployments and do not establish local
Apple-Silicon GEC quality or latency. A token-edit tagger remains the lower-risk
specialized experiment.

### Hybrid training corpus

`batch_checker/build_hybrid_corpus.py` builds deterministic train, validation,
and test JSONL with exact character edits and source provenance. It corrupts
clean text with inspectable agreement, article, verb-form, punctuation, and
capitalization rules; ordinary spelling is left to `NSSpellChecker`.

```bash
uv run python batch_checker/build_hybrid_corpus.py \
  datasets/hybrid-training/manifest.json \
  datasets/hybrid-training/prepared \
  --identity-ratio 0.5 --variants-per-text 2
```

The split is assigned from the original clean document before variants are
created, preventing leakage. Identity examples calibrate abstention. Manifests
must name every source, license, and commercial-use status; research-only
sources are rejected unless `--allow-research-only` is explicit. Synthetic
pretraining should be followed by licensed human-edited fine-tuning and clean
text calibration rather than replacing real evaluation with synthetic data.

Concise-Lite is CC BY 4.0. IteraTeR is distributed for research by its authors;
review its upstream terms before redistribution or commercial use. The
optional `iterater-style` split is not part of `style-core`, because its label
captures stylistic preference and does not always imply a material improvement.
The Stanford Politeness Corpus and the Pavlick formality scores are research
datasets; review their upstream terms before redistribution.
