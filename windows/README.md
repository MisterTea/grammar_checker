# GrammarChecker for Windows

A notification-area app that checks the focused text field in other Windows
applications, like the macOS menu-bar client. It underlines spelling, grammar,
and punctuation errors in red and material style suggestions in yellow. Click
an underline, or hover over it for a second, to open a card with **Accept**
and **Dismiss**. Everything runs on the computer: the Windows spell checker
for spelling and Gemma 4 E2B in a bundled llama.cpp server for the rest.

## Install

Download `GrammarChecker-Windows-<version>-x64.zip` from the **Build**
workflow (Actions → Build → Run workflow), unzip it anywhere, and run
`GrammarChecker.exe`. The build is not code-signed, so SmartScreen asks for
confirmation the first time. On first run the app:

- downloads the model (about 3 GB) to `%LOCALAPPDATA%\GrammarChecker` and
  verifies its SHA-256 before loading it;
- registers itself to start when you sign in (**Launch at Login** in the
  tray menu turns this off).

Windows 10 1809 or later is required. llama.cpp uses Vulkan when the GPU
driver provides it and the CPU otherwise.

## Using it

The tray menu shows the model's state and has these items:
- turn checking on or off (off also unloads the model from memory);
- Launch at Login;
- download, retry, or cancel the model download;
- turn checking back on in apps where it is off;
- remove the downloaded model;
- quit.

The card's gear button turns checking off in the current app.

Fields are checked when they are editable text that accepts typing: Edit or
Document controls that are enabled, not password fields, and not read-only.
Accepting a suggestion selects the text through UI Automation and types the
replacement, so the app's undo works as usual. Fields that refuse selection
fall back to replacing the whole value.

## How it works

The code is in three crates:

| Crate | Contents |
|---|---|
| `core` | Platform-independent: prompts, chunking, edit policy, carry-over, the grammar rewrite check, the engine and its cache, the coordinator state machine, the llama-server runtime, the model manager, settings, and the scripted runtime. Tested on any OS. |
| `app` | Windows only: UI Automation, `ISpellChecker`, the overlay windows, the tray icon, launch at login, single instance, and DPI awareness. |
| `systemtests` | Drives the built app and Notepad end to end. |

Checking follows macOS step for step:
- **Chunks:** text is split into sentence chunks of at most 400 characters, and the chunk nearest the caret goes first. Results are cached per chunk.
- **Corrections:** grammar and punctuation decode together on llama-server's two slots. Style runs after them so it never delays red underlines.
- **Grammar:** the model rewrites the text. In the same conversation it is then asked whether the rewrite fixes a clear error, and the rewrite's word-level changes are kept when P(yes) ≥ 0.7. This is the macOS `GrammarRewrite` pipeline; `batch_checker/grammar_rewrite.py` is the benchmarked version.
- **Server:** llama-server runs the same requests as macOS: same arguments, port 39281, greedy decoding and no reasoning.

`batch_checker/test_prompt_parity.py` keeps the prompts and style rules
identical to the benchmarked ones.

The UI thread owns the tray icon, the underline window (layered and
click-through) and the card (never activates). A low-level mouse hook
watches hovers and clicks without consuming them. A separate thread owns
every UI Automation object, polls the focused field every 450 ms, and starts
checks on worker threads. The app puts itself in a job object, so
llama-server exits with it, even after a crash.

## Build and test

```bash
cd windows
cargo test                      # core tests; also run on macOS and Linux
cargo build --release           # on Windows: target/release/GrammarChecker.exe
scripts/package_release.sh      # on Windows (Git Bash + 7-Zip): build/dist/*.zip
```

`scripts/bootstrap_llama.sh` downloads llama.cpp release b11153
(`win-vulkan-x64`) into `build/llama` and verifies it. b11153 is the closest
release to the macOS app's pinned commit. When running from `target/`, point
the app at the server with `GRAMMAR_CHECKER_LLAMA_SERVER=build\llama\llama-server.exe`.

From macOS you can type-check the Windows code with
`cargo clippy --target x86_64-pc-windows-gnu --all-targets` (after
`rustup target add x86_64-pc-windows-gnu`), and link it with
`cargo zigbuild --target x86_64-pc-windows-gnu --release`.

The system tests start the app with the scripted model from the macOS app and
open Notepad. They type with real keyboard input, then check:
- the spelling, grammar and style underlines appear;
- clicking an underline opens its card;
- Accept changes Notepad's text;
- Dismiss hides a suggestion for good.

```bash
target/release/grammar-checker-system-tests.exe --app target/release/GrammarChecker.exe --work %TEMP%\gc-system
```

The app takes the same test hooks as macOS: `GRAMMAR_CHECKER_SCRIPT`,
`GRAMMAR_CHECKER_SCRIPT_LOG` and `GRAMMAR_CHECKER_STATE_FILE`. The state
file also reports where the open card's buttons are.

## Differences from macOS

- No settings window. Its controls (model download, turned-off apps) are in
  the tray menu and the card's gear menu.
- No Accessibility permission is needed; UI Automation is available to every
  desktop app. Elevated (administrator) apps can't be read from a normal
  process, so they aren't checked.
- Text in browsers is checked when the browser exposes the field through UI
  Automation, which Chrome, Edge, and Firefox do for standard text fields.
