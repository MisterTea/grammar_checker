from __future__ import annotations

import json
from pathlib import Path
import tempfile
import unittest

from batch_checker import build_hybrid_corpus


class SyntheticRuleTests(unittest.TestCase):
    def test_rules_create_targeted_errors(self) -> None:
        self.assertEqual(
            build_hybrid_corpus.singular_agreement("She is ready."),
            "She are ready.",
        )
        self.assertEqual(
            build_hybrid_corpus.remove_contraction_apostrophe("It isn't ready."),
            "It isnt ready.",
        )
        self.assertEqual(
            build_hybrid_corpus.wrong_participle("He has gone home."),
            "He has went home.",
        )

    def test_character_edits_reconstruct_target(self) -> None:
        source = "She are ready"
        target = "She is ready"
        edits = build_hybrid_corpus.character_edits(source, target)
        revised = source
        for edit in reversed(edits):
            start = int(edit["start"])
            revised = (
                revised[:start]
                + str(edit["replacement"])
                + revised[start + int(edit["length"]) :]
            )
        self.assertEqual(revised, target)


class CorpusBuildTests(unittest.TestCase):
    def write_manifest(
        self, root: Path, *, commercial_use: bool = True
    ) -> Path:
        (root / "clean.txt").write_text(
            "She is ready.\nWhere are the keys?\n",
            encoding="utf-8",
        )
        manifest = root / "manifest.json"
        manifest.write_text(
            json.dumps(
                {
                    "sources": [
                        {
                            "name": "unit-clean",
                            "path": "clean.txt",
                            "format": "text",
                            "license": "CC0-1.0",
                            "commercial_use": commercial_use,
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        return manifest

    def test_builds_provenance_and_leakage_safe_splits(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = self.write_manifest(root)
            output = root / "output"
            report = build_hybrid_corpus.build(
                manifest,
                output,
                seed=42,
                identity_ratio=1,
                variants_per_text=4,
                allow_research_only=False,
            )
            self.assertGreater(sum(report["counts"].values()), 2)
            rows = []
            for split in ("train", "validation", "test"):
                rows.extend(
                    json.loads(line)
                    for line in (output / f"{split}.jsonl")
                    .read_text(encoding="utf-8")
                    .splitlines()
                )
            splits_by_document: dict[str, set[str]] = {}
            for row in rows:
                splits_by_document.setdefault(
                    row["source_document_sha256"], set()
                ).add(row["split"])
                self.assertEqual(row["license"], "CC0-1.0")
            self.assertTrue(
                all(len(splits) == 1 for splits in splits_by_document.values())
            )

    def test_rejects_research_only_data_without_explicit_flag(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = self.write_manifest(root, commercial_use=False)
            with self.assertRaisesRegex(ValueError, "research-only"):
                build_hybrid_corpus.build(
                    manifest,
                    root / "output",
                    seed=42,
                    identity_ratio=0.5,
                    variants_per_text=1,
                    allow_research_only=False,
                )


if __name__ == "__main__":
    unittest.main()
