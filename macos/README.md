# GrammarChecker for macOS

GrammarChecker is a local menu-bar writing assistant for macOS 14 or newer. It
uses the macOS Accessibility API to inspect the focused editable control and
draws screen-aligned suggestion underlines. Standard AppKit fields and
accessible HTML inputs in Chrome, Brave, and Firefox are supported without a
browser extension.

## Privacy and limitations

- Text is sent only to the local llama.cpp process bound to `127.0.0.1`.
- Password/secure fields are rejected before their values are read.
- Text is never persisted or logged.
- Custom controls that do not expose an Accessibility value or text-range
  bounds cannot receive correctly positioned underlines. The app does not use
  OCR or screen capture to read text.
- Browser accessibility implementations differ. Standard `input`, `textarea`,
  and `contenteditable` fields are the supported browser surface.
- The app is intentionally not sandboxed because it requires cross-application
  Accessibility access. Distribution builds should be Developer ID signed and
  notarized.

## Build

Requirements: Xcode 27, XcodeGen, CMake, and an Apple-silicon Mac.

```bash
cd macos
./scripts/bootstrap_llama.sh
xcodegen generate
xcodebuild -project GrammarCheckerMac.xcodeproj \
  -scheme GrammarCheckerMac -destination 'platform=macOS' build
```

`bootstrap_llama.sh` pins llama.cpp to
`bd4f514db14d87fded667787a7a963bfbaa98e89`, builds a Metal-enabled
`llama-server`, and installs it as an app resource. Pass `--xcframework` to
also produce and vendor the official Apple XCFramework.

To install a Release build in `/Applications`, run:

```bash
./scripts/install_local.sh
```

Ad-hoc signatures change with every build, so macOS would drop the
Accessibility grant after each rebuild. The script signs with a persistent
self-signed identity kept in its own keychain under
`~/Library/Application Support/GrammarChecker-signing/`, so a grant survives
reinstalls. If the app keeps asking for permission after switching signing
methods, clear stale entries with
`tccutil reset Accessibility com.mistertea.grammarchecker.macos`.

## First run

1. Launch GrammarChecker from Xcode or a signed Applications-folder build.
2. Approve the Accessibility prompt in System Settings → Privacy & Security →
   Accessibility.
3. Keep checking enabled. The app downloads Gemma 4 E4B Instruct Q4_K_M
   (4,977,171,584 bytes), displays progress, verifies SHA-256
   `85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87`,
   and atomically installs it under
   `~/Library/Application Support/GrammarChecker/`.
4. Focus a supported text field and pause typing for about one second.

The menu can disable checking, toggle launch at login, open Settings, remove
the downloaded model, or quit. Disabling checking cancels pending work,
removes overlays, terminates llama.cpp, and releases model memory.

For a command-line model install, run:

```bash
./scripts/fetch_model.sh
```

The GGUF is from `unsloth/gemma-4-E4B-it-GGUF` at pinned revision
`bfc15c382204943c3a8fff0c750b94ae2364d7a3`. Review and comply with the Gemma
license before redistribution.

## Tests

```bash
scripts/run_tests.sh           # unit tests, with per-file coverage
scripts/run_system_tests.sh    # the built app, driven through Accessibility
```

The unit tests (`Tests/Unit`) run the coordinator, overlay, menu, model
manager, and llama-server runtime against fakes of Accessibility, the model,
and the OS: parsing and UTF-16 ranges, overlap and confidence rejection, style
filtering, debounce and rechecks, carryover of untouched underlines, hover and
click cards, downloads and checksum failures, server startup and crashes, and
model load/unload.

The system tests (`SystemTests/main.swift`) launch a Debug build and the
`GrammarCheckerFixture` app, type into its fields through Accessibility, and
check the app's underlines, cards, and menu. By default a scripted model
(`GRAMMAR_CHECKER_SCRIPT`) answers instantly, so the scenarios are
deterministic: corrections before style, apply and recheck, hover and dismiss,
carryover while typing, multi-line fields, secure and oversized fields, focus
and app switches, turning checking off and on, and recovery from a failed
check. `--live` runs the live scenarios against the downloaded model instead,
and `--filter NAME` runs one scenario. Results, screenshots, JUnit XML, and a
coverage report go to `build/system-tests/<timestamp>/`. The terminal needs
Accessibility permission. The Debug build is signed with the local signing
identity, so the installed app's grant covers it. The installed app is quit
during the run and reopened afterwards.

`Tests/Fixtures/browser-fields.html` provides browser controls for manual
Accessibility smoke testing.

Live smoke checks run automatically when the model is installed (set
`GRAMMAR_CHECKER_SKIP_LIVE_TESTS=1` in the test scheme to skip them). They
cover:

- spelling: `Teh report is ready.`
- grammar: `She go to the store yesterday.`
- material style (tone): `This plan is pointless and you clearly didn't think it through.`
- negative style: `The report is clear and complete.`

## Demo recordings

Grant Screen Recording and Automation permission to the terminal running the
scripts, build both app targets, ensure the model is ready, then run:

```bash
./scripts/record_focused_suite.sh
```

MP4 output is written to `artifacts/demos/`. The suite covers the fixture app,
TextEdit, Notes, Chrome, Brave, and Firefox. Recording scripts do not bypass
macOS privacy controls.
