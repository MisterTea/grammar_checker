from __future__ import annotations

import json
import unittest
from unittest import mock

from batch_checker import benchmark_gec, benchmark_joint
from batch_checker.benchmark_style import StyleExample


def example(
    identifier: str, category: str, dataset: str | None = None
) -> StyleExample:
    source = f"{identifier} source"
    return StyleExample(
        id=identifier,
        dataset=dataset or category,
        source=source,
        references=[f"{identifier} reference"],
        expected_intent=category,
        should_suggest=category != "none",
        provenance="unit test",
    )


class SplitTests(unittest.TestCase):
    def test_stable_bucket_is_deterministic(self) -> None:
        self.assertEqual(
            benchmark_joint.stable_bucket("paired example"),
            benchmark_joint.stable_bucket("paired example"),
        )

    def test_balanced_selection_includes_each_clean_origin(self) -> None:
        examples = []
        for category in benchmark_joint.CATEGORIES:
            examples.extend(example(f"{category}-{index}", category) for index in range(6))
            dataset = {
                "spelling": "bea60k-clean",
                "grammar": "coedit-gec-clean",
                "style": "style-core-clean",
            }[category]
            examples.extend(
                example(f"{category}-clean-{index}", "none", dataset)
                for index in range(6)
            )
        selected = benchmark_joint.select_balanced(examples, per_class=3, offset=0)
        counts = {
            category: sum(item.expected_intent == category for item in selected)
            for category in (*benchmark_joint.CATEGORIES, "none")
        }
        self.assertEqual(
            counts, {"spelling": 3, "grammar": 3, "style": 3, "none": 3}
        )
        self.assertEqual(
            {item.dataset for item in selected if item.expected_intent == "none"},
            {"coedit-gec-clean", "style-core-clean"},
        )


class ScoringTests(unittest.TestCase):
    def test_perfect_category_predictions_are_feasible(self) -> None:
        examples = [
            example("spelling", "spelling"),
            example("grammar", "grammar"),
            example("style", "style"),
            example("clean", "none", "style-core-clean"),
        ]
        predictions = []
        for item in examples:
            edits = (
                []
                if item.expected_intent == "none"
                else [{"category": item.expected_intent}]
            )
            predictions.append(
                {
                    "id": item.id,
                    "edits": edits,
                    "revised": item.references[0],
                    "error": None,
                }
            )
        report = benchmark_joint.score_rows(examples, predictions)
        self.assertTrue(report["feasible"])
        self.assertEqual(report["macro_f0_5"], 1.0)
        self.assertEqual(report["clean_false_positive_rate"], 0.0)

    def test_clean_false_positives_violate_constraint(self) -> None:
        examples = [
            example(f"clean-{index}", "none", "style-core-clean")
            for index in range(20)
        ]
        predictions = [
            {
                "id": item.id,
                "edits": ([{"category": "style"}] if index == 0 else []),
                "revised": item.source,
                "error": None,
            }
            for index, item in enumerate(examples)
        ]
        report = benchmark_joint.score_rows(examples, predictions)
        self.assertTrue(report["feasible"])

        predictions[1]["edits"] = [{"category": "style"}]
        report = benchmark_joint.score_rows(examples, predictions)
        self.assertFalse(report["feasible"])
        self.assertEqual(report["clean_false_positive_rate"], 0.1)

    def test_malformed_response_violates_constraint(self) -> None:
        item = example("clean", "none", "style-core-clean")
        report = benchmark_joint.score_rows(
            [item],
            [
                {
                    "id": item.id,
                    "edits": [],
                    "revised": item.source,
                    "error": "invalid JSON",
                }
            ],
        )
        self.assertFalse(report["feasible"])


class StandardBenchmarkAdapterTests(unittest.TestCase):
    def test_structured_profile_applies_valid_edit(self) -> None:
        response = json.dumps(
            {
                "edits": [
                    {
                        "start": 4,
                        "length": 2,
                        "source": "go",
                        "replacement": "goes",
                        "category": "grammar",
                        "confidence": 0.95,
                        "rationale": "Corrects agreement.",
                    }
                ]
            }
        )
        with mock.patch.object(
            benchmark_gec, "generate_openai", return_value=response
        ):
            revised = benchmark_gec.generate_vllm(
                "test", "structured", "She go home.", 128, "http://localhost"
            )
        self.assertEqual(revised, "She goes home.")

    def test_t5_prefix_matches_model_card(self) -> None:
        self.assertEqual(benchmark_gec.t5_task_prefix("Unbabel/gec-t5_small"), "gec: ")
        self.assertEqual(
            benchmark_gec.t5_task_prefix("vennify/t5-base-grammar-correction"),
            "grammar: ",
        )

    def test_t5_sentences_split_tokenized_text(self) -> None:
        self.assertEqual(
            benchmark_gec.t5_sentences("You bet the ' under ' . If more , bet over ."),
            ["You bet the ' under ' .", "If more , bet over ."],
        )


if __name__ == "__main__":
    unittest.main()
