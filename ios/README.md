# iOS Grammar Checker

This directory contains an iOS app and a custom keyboard extension that mirror
the Android and macOS behavior using LiteRT-LM and Gemma 4 E4B.

## What is included

- `GrammarCheckerApp` (host app)
- `GrammarKeyboard` (custom keyboard extension)
- Shared `MediaPipeGrammarChecker` used by both targets

## Important platform note

On iOS, an app cannot draw an accessibility overlay over arbitrary third-party apps the same way Android can.
The iOS way to work across text fields in other apps is a **custom keyboard extension**. This project uses that approach.

## Setup

1. Open `GrammarCheckerIOS.xcodeproj` in Xcode. Swift Package Manager resolves
   the vendored official LiteRT-LM 0.17.1 Swift wrapper and its signed binary
   release.
2. Select a development team for both targets and register the
   `group.com.mistertea.grammarchecker` App Group capability.
3. Build/install on a physical iPhone.
4. Launch the host app once and leave it open while the model downloads.
5. Enable the keyboard:
   - iOS Settings > General > Keyboard > Keyboards > Add New Keyboard > `GrammarKeyboard`
   - Tap `GrammarKeyboard` and enable **Allow Full Access**.

## Model file

The app downloads the official 3.66 GB
`litert-community/gemma-4-E4B-it-litert-lm` model on first launch and stores it
in the shared App Group container as `gemma-4-E4B-it.litertlm`. This is the
same Gemma 4 E4B model family used by Android AI Core FULL and the macOS app.
The host app and keyboard reuse one downloaded file.

All three platforms use the same conservative structured prompt and accept
spelling, grammar, and material style edits. iOS uses the LiteRT-LM Swift API;
the previous MediaPipe LLM Inference API is maintenance-only and does not
support Gemma 4 E4B on iOS.

Gemma 4 E4B requires a recent high-memory iPhone. The model card reports about
961 MB peak memory on CPU and 3.38 GB on GPU for an iPhone 17 Pro. iOS can
impose a substantially lower memory limit on custom keyboard extensions, so
the host app is the reliable deployment target; keyboard availability depends
on the device and current extension memory budget.

