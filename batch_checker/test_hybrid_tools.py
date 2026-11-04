from __future__ import annotations

import unittest

from batch_checker.report_hybrid_baseline import latency_summary
from batch_checker.select_grammar_candidate import select_candidate


class CandidateSelectionTests(unittest.TestCase):
    def test_selects_accuracy_after_applying_release_gates(self) -> None:
        candidates = [
            {
                "name": "fast",
                "local_measurement": True,
                "grammar_f0_5": 0.70,
                "p95_ms": 500,
                "clean_false_positive_rate": 0.02,
                "model_bytes": 100,
            },
            {
                "name": "accurate",
                "local_measurement": True,
                "grammar_f0_5": 0.80,
                "p95_ms": 2500,
                "clean_false_positive_rate": 0.04,
                "model_bytes": 200,
            },
            {
                "name": "published-only",
                "local_measurement": False,
                "grammar_f0_5": 0.90,
                "p95_ms": 100,
                "clean_false_positive_rate": 0.01,
                "model_bytes": 100,
            },
        ]
        selected, evaluated = select_candidate(
            candidates,
            max_p95_ms=3000,
            max_false_positive_rate=0.05,
            max_model_bytes=1000,
        )
        self.assertEqual(selected["name"], "accurate")
        self.assertFalse(evaluated[2]["eligible"])

    def test_rejects_when_no_candidate_meets_latency(self) -> None:
        with self.assertRaisesRegex(ValueError, "No candidate"):
            select_candidate(
                [
                    {
                        "name": "slow",
                        "local_measurement": True,
                        "grammar_f0_5": 1,
                        "p95_ms": 4000,
                        "clean_false_positive_rate": 0,
                        "model_bytes": 1,
                    }
                ],
                max_p95_ms=3000,
                max_false_positive_rate=0.05,
                max_model_bytes=1000,
            )


class BaselineReportTests(unittest.TestCase):
    def test_latency_summary_uses_nearest_rank_percentiles(self) -> None:
        report = latency_summary(
            [{"latency_ms": value} for value in (1, 2, 3, 4, 100)]
        )
        self.assertEqual(report["p50_ms"], 3)
        self.assertEqual(report["p95_ms"], 100)
        self.assertEqual(report["max_ms"], 100)


if __name__ == "__main__":
    unittest.main()
