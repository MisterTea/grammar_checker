from __future__ import annotations

import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest import mock

from batch_checker import benchmark_style


class SuggestionPolicyTests(unittest.TestCase):
    def test_rebases_unique_source_with_bad_model_length(self) -> None:
        text = "Due to the fact that it rained, we stayed home."
        raw = {
            "start": 0,
            "length": 17,
            "source": "Due to the fact that",
            "replacement": "Because",
            "category": "style",
            "confidence": 0.95,
            "rationale": "Removes wordiness for concision",
        }
        edit = benchmark_style.resolve_edit(raw, text)
        self.assertIsNotNone(edit)
        assert edit is not None
        self.assertEqual(edit.length, 20)
        self.assertEqual(
            benchmark_style.apply_edits(text, [edit]),
            "Because it rained, we stayed home.",
        )

    def test_locates_offsetless_edit_by_unique_source(self) -> None:
        text = "🙂 She go home."
        raw = {
            "source": "She go",
            "replacement": "She goes",
            "category": "grammar",
            "confidence": 0.95,
            "rationale": "Fixes agreement.",
        }
        edit = benchmark_style.resolve_edit(raw, text)
        assert edit is not None
        self.assertEqual((edit.start, edit.length), (3, 6))
        self.assertEqual(
            benchmark_style.apply_edits(text, [edit]), "🙂 She goes home."
        )

    def test_rejects_offsetless_edit_with_ambiguous_source(self) -> None:
        raw = {
            "source": "the",
            "replacement": "a",
            "category": "grammar",
            "confidence": 0.95,
            "rationale": "Fixes article.",
        }
        self.assertIsNone(
            benchmark_style.resolve_edit(raw, "the cat saw the dog.")
        )

    def test_rejects_synonym_only_style_edit(self) -> None:
        raw = {
            "start": 4,
            "length": 5,
            "source": "quick",
            "replacement": "rapid",
            "category": "style",
            "confidence": 0.99,
            "rationale": "An alternative word",
        }
        self.assertIsNone(
            benchmark_style.resolve_edit(raw, "The quick fox jumped.")
        )

    def test_utf16_offsets_support_emoji(self) -> None:
        text = "🙂 She go home."
        raw = {
            "start": 7,
            "length": 2,
            "source": "go",
            "replacement": "goes",
            "category": "grammar",
            "confidence": 0.99,
            "rationale": "Subject-verb agreement",
        }
        edit = benchmark_style.resolve_edit(raw, text)
        self.assertIsNotNone(edit)
        assert edit is not None
        self.assertEqual(edit.python_start, 6)


class TwoCallTests(unittest.TestCase):
    TEXT = "She go due to the fact that it rained."
    GRAMMAR = {
        "source": "go", "replacement": "goes", "category": "grammar",
        "confidence": 0.95, "rationale": "Corrects agreement.",
    }
    STYLE = {
        "source": "due to the fact that", "replacement": "because",
        "category": "style", "confidence": 0.95, "rationale": "Improves concision.",
    }

    def test_each_call_contributes_only_its_categories(self) -> None:
        edits = benchmark_style.two_call_edits(
            {"edits": [self.STYLE]}, {"edits": [self.GRAMMAR]}, self.TEXT
        )
        self.assertEqual(edits, [])

    def test_merges_corrections_and_style(self) -> None:
        edits = benchmark_style.two_call_edits(
            {"edits": [self.GRAMMAR]}, {"edits": [self.STYLE]}, self.TEXT
        )
        self.assertEqual(
            benchmark_style.apply_edits(self.TEXT, edits),
            "She goes because it rained.",
        )

    def test_corrections_win_overlaps(self) -> None:
        overlapping = {**self.STYLE, "source": "go due to the fact that"}
        edits = benchmark_style.two_call_edits(
            {"edits": [self.GRAMMAR]}, {"edits": [overlapping]}, self.TEXT
        )
        self.assertEqual([edit.category for edit in edits], ["grammar"])


class TruncatedResponseTests(unittest.TestCase):
    def test_keeps_complete_edits_before_token_limit(self) -> None:
        raw = (
            '{"edits":[{"source":"a}","replacement":"b","category":"grammar"},'
            '{"source":"c","replacement":"d","category":"spelling"},'
            '{"source":"e","replac'
        )
        parsed = benchmark_style.parse_json_response(raw)
        self.assertEqual([edit["source"] for edit in parsed["edits"]], ["a}", "c"])

    def test_rejects_truncation_before_first_edit(self) -> None:
        with self.assertRaises(ValueError):
            benchmark_style.parse_json_response('{"edits":[{"source":"e","rep')


class ResumeTests(unittest.TestCase):
    def test_resume_drops_truncated_and_trailing_rows(self) -> None:
        examples = [
            benchmark_style.StyleExample(
                id=name,
                dataset="test",
                source="Text.",
                references=["Text."],
                expected_intent="none",
                should_suggest=False,
                provenance="unit test",
            )
            for name in ("a", "b", "c")
        ]
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "predictions.jsonl"
            output.write_text(
                '{"id": "a"}\n{"id": "b"}\n{"id": "c", "raw": "trunc\n{"id": "x"}\n',
                encoding="utf-8",
            )
            rows = benchmark_style.resumable_prefix(output, examples)
            self.assertEqual([row["id"] for row in rows], ["a", "b"])
            self.assertEqual(
                output.read_text(encoding="utf-8"), '{"id": "a"}\n{"id": "b"}\n'
            )


class ScoringTests(unittest.TestCase):
    def test_perfect_predictions_reward_edits_and_abstention(self) -> None:
        positive = benchmark_style.StyleExample(
            id="positive",
            dataset="test",
            source="Due to the fact that it rained.",
            references=["Because it rained."],
            expected_intent="style",
            should_suggest=True,
            provenance="unit test",
        )
        negative = benchmark_style.StyleExample(
            id="negative",
            dataset="test",
            source="Because it rained.",
            references=["Because it rained."],
            expected_intent="none",
            should_suggest=False,
            provenance="unit test",
        )
        predictions = [
            {
                "id": "positive",
                "edits": [
                    {
                        "category": "style",
                        "confidence": 0.95,
                    }
                ],
                "revised": "Because it rained.",
                "error": None,
            },
            {
                "id": "negative",
                "edits": [],
                "revised": "Because it rained.",
                "error": None,
            },
        ]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples_path = root / "examples.jsonl"
            predictions_path = root / "predictions.jsonl"
            benchmark_style.write_examples(examples_path, [positive, negative])
            benchmark_style.write_jsonl(predictions_path, predictions)
            with contextlib.redirect_stdout(io.StringIO()):
                report = benchmark_style.score_predictions(
                    examples_path, predictions_path, None
                )
        self.assertEqual(report["suggestion_precision"], 1)
        self.assertEqual(report["suggestion_recall"], 1)
        self.assertEqual(report["no_edit_accuracy"], 1)
        self.assertEqual(report["reference_exact_match"], 1)

    def test_prediction_ids_can_select_balanced_subset(self) -> None:
        examples = [
            benchmark_style.StyleExample(
                id=f"id-{index}",
                dataset="test",
                source=f"source {index}",
                references=[f"reference {index}"],
                expected_intent="style",
                should_suggest=True,
                provenance="unit test",
            )
            for index in range(3)
        ]
        predictions = [
            {
                "id": "id-2",
                "edits": [],
                "revised": "source 2",
                "error": None,
            }
        ]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples_path = root / "examples.jsonl"
            predictions_path = root / "predictions.jsonl"
            benchmark_style.write_examples(examples_path, examples)
            benchmark_style.write_jsonl(predictions_path, predictions)
            with contextlib.redirect_stdout(io.StringIO()):
                report = benchmark_style.score_predictions(
                    examples_path, predictions_path, None
                )
        self.assertEqual(report["examples"], 1)
        self.assertEqual(report["confusion"]["fn"], 1)


class ParserTests(unittest.TestCase):
    def test_run_retries_invalid_json_with_varied_instruction(self) -> None:
        item = benchmark_style.StyleExample(
            id="retry",
            dataset="test",
            source="Already correct.",
            references=["Already correct."],
            expected_intent="none",
            should_suggest=False,
            provenance="unit test",
        )
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples_path = root / "examples.jsonl"
            output_path = root / "predictions.jsonl"
            benchmark_style.write_examples(examples_path, [item])
            with (
                mock.patch.object(
                    benchmark_style,
                    "generate_openai",
                    side_effect=['{"edits": [}', '{"edits": []}'],
                ) as generate,
                mock.patch.object(benchmark_style.time, "sleep"),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                benchmark_style.run_benchmark(
                    examples_path=examples_path,
                    output=output_path,
                    model="test",
                    backend="openai",
                    host="http://localhost",
                    limit=0,
                    max_tokens=64,
                    resume=False,
                    batch_size=1,
                    system_prompt="base prompt",
                    selection_offset=0,
                    input_format="plain",
                )
        self.assertEqual(generate.call_count, 2)
        self.assertEqual(generate.call_args_list[0].args[4], "base prompt")
        self.assertIn("retry 1", generate.call_args_list[1].args[4])

    def test_limited_selection_round_robins_component_datasets(self) -> None:
        examples = []
        for dataset in ("concise-lite", "iterater-clarity", "iterater-coherence"):
            for index in range(3):
                examples.append(
                    benchmark_style.StyleExample(
                        id=f"{dataset}-positive-{index}",
                        dataset=dataset,
                        source="wordy",
                        references=["clear"],
                        expected_intent="style",
                        should_suggest=True,
                        provenance="unit test",
                    )
                )
                examples.append(
                    benchmark_style.StyleExample(
                        id=f"{dataset}-negative-{index}",
                        dataset=dataset,
                        source="clear",
                        references=["clear"],
                        expected_intent="none",
                        should_suggest=False,
                        provenance="unit test",
                    )
                )
        selected = benchmark_style.select_examples(examples, 6)
        self.assertEqual(
            {example.dataset for example in selected},
            {"concise-lite", "iterater-clarity", "iterater-coherence"},
        )
        self.assertEqual(sum(example.should_suggest for example in selected), 3)

    def test_selection_offset_produces_disjoint_balanced_subset(self) -> None:
        examples = []
        for should_suggest in (True, False):
            for index in range(4):
                examples.append(
                    benchmark_style.StyleExample(
                        id=f"{should_suggest}-{index}",
                        dataset="test",
                        source=f"source {index}",
                        references=[f"reference {index}"],
                        expected_intent="style" if should_suggest else "none",
                        should_suggest=should_suggest,
                        provenance="unit test",
                    )
                )
        first = benchmark_style.select_examples(examples, 4)
        second = benchmark_style.select_examples(examples, 4, offset=2)
        self.assertEqual(sum(example.should_suggest for example in second), 2)
        self.assertTrue(
            {example.id for example in first}.isdisjoint(
                example.id for example in second
            )
        )

    def test_parses_fenced_json(self) -> None:
        value = benchmark_style.parse_json_response(
            '```json\n{"edits": []}\n```'
        )
        self.assertEqual(value, {"edits": []})

    def test_jsonl_helpers_preserve_unicode(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "rows.jsonl"
            benchmark_style.write_jsonl(path, [{"text": "🙂"}])
            self.assertEqual(
                benchmark_style.read_jsonl(path), [{"text": "🙂"}]
            )


if __name__ == "__main__":
    unittest.main()
