from __future__ import annotations

from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[1]


def prompt_from(path: Path, name: str) -> str:
    text = path.read_text(encoding="utf-8")
    match = re.search(
        rf'(?:static let {name}|val {name}: String)\s*=\s*"""\n(.*?)\n\s*"""',
        text,
        re.DOTALL,
    )
    if not match:
        raise AssertionError(f"{name} prompt not found in {path}")
    lines = match.group(1).splitlines()
    indent = min(
        len(line) - len(line.lstrip()) for line in lines if line.strip()
    )
    return "\n".join(line[indent:].rstrip() for line in lines).strip()


PLATFORM_PATHS = [
    ROOT
    / "android/app/src/main/java/com/mistertea/grammarchecker"
    / "GrammarCheckerEngine.kt",
    ROOT / "ios/Sources/Shared/GrammarPrompt.swift",
    ROOT / "macos/Sources/Suggestions/SuggestionEngine.swift",
]


def style_reasons_from(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    match = re.search(
        r'(?:materialReasons|reasons|material_reasons)\s*=\s*(?:listOf\(|[\[(])'
        r'([^\])]*)',
        text,
    )
    if not match:
        raise AssertionError(f"Style reasons not found in {path}")
    return set(re.findall(r'"([a-z]+)"', match.group(1)))


class CrossPlatformPromptParityTests(unittest.TestCase):
    def test_android_ios_and_macos_use_identical_prompts(self) -> None:
        for name in ("grammar", "punctuation", "spelling", "style"):
            benchmarked = (
                (ROOT / f"batch_checker/prompts/e2b_{name}.txt")
                .read_text(encoding="utf-8")
                .strip()
            )
            for path in PLATFORM_PATHS:
                self.assertEqual(prompt_from(path, name), benchmarked, (path, name))

    def test_macos_grammar_rewrite_prompts_match_benchmark(self) -> None:
        macos = ROOT / "macos/Sources/Suggestions/SuggestionEngine.swift"
        for name, swift_name in (("grammar_rewrite", "grammarRewrite"), ("grammar_check", "grammarCheck")):
            benchmarked = (ROOT / f"batch_checker/prompts/e2b_{name}.txt").read_text(encoding="utf-8").strip()
            self.assertEqual(prompt_from(macos, swift_name), benchmarked, name)

    def test_windows_prompts_match_benchmark(self) -> None:
        text = (ROOT / "windows/core/src/prompts.rs").read_text(encoding="utf-8")
        for name in ("grammar_rewrite", "grammar_check", "punctuation", "style"):
            match = re.search(rf'pub const {name.upper()}: &str = r#"(.*?)"#;', text, re.DOTALL)
            self.assertIsNotNone(match, name)
            benchmarked = (ROOT / f"batch_checker/prompts/e2b_{name}.txt").read_text(encoding="utf-8").strip()
            self.assertEqual(match.group(1), benchmarked, name)

    def test_style_reasons_match_benchmark_scorer(self) -> None:
        expected = style_reasons_from(ROOT / "batch_checker/benchmark_style.py")
        self.assertIn("coher", expected)
        for path in [*PLATFORM_PATHS, ROOT / "windows/core/src/policy.rs"]:
            self.assertEqual(style_reasons_from(path), expected, path)


if __name__ == "__main__":
    unittest.main()
