"""The same cases as `macos/Tests/Unit/GrammarRewriteTests.swift`."""

from __future__ import annotations

import json
import unittest

import grammar_rewrite as g


def edits(text: str, rewrite: str, misspelled: frozenset[str] = frozenset()) -> list[list]:
    found = g.edits(text, rewrite, misspelled.__contains__)
    return [[edit["source"], edit["replacement"], edit["start"], edit["length"]] for edit in found]


class GrammarRewriteTests(unittest.TestCase):
    def test_a_changed_word_becomes_an_edit(self) -> None:
        self.assertEqual(edits("She go to the store yesterday.", "She went to the store yesterday."), [["go", "went", 4, 2]])

    def test_an_insertion_replaces_the_preceding_word(self) -> None:
        self.assertEqual(edits("I went store.", "I went to the store."), [["went", "went to the", 2, 4]])
        self.assertEqual(edits("Dog barked.", "The dog barked."), [["Dog", "The dog", 0, 3]])

    def test_a_deletion_removes_the_space_before_it(self) -> None:
        self.assertEqual(edits("He has has gone.", "He has gone."), [[" has", "", 6, 4]])

    def test_offsets_are_utf16(self) -> None:
        self.assertEqual(edits("🙂 She go home.", "🙂 She goes home."), [["go", "goes", 7, 2]])

    def test_punctuation_capitalization_and_spelling_are_left_to_the_other_passes(self) -> None:
        self.assertEqual(edits("Hi I wanted to say thanks.", "Hi, I wanted to say thanks."), [])
        self.assertEqual(edits("See you on monday.", "See you on Monday."), [])
        self.assertEqual(
            edits("The team recieved the notes.", "The team received the notes.", frozenset({"recieved"})), []
        )
        self.assertEqual(
            edits("The team recieve the notes.", "The team received the notes."), [["recieve", "received", 9, 7]]
        )

    def test_a_dissimilar_rewrite_is_ignored(self) -> None:
        self.assertEqual(edits("She go to the store.", "Sorry, I can't help with that."), [])
        self.assertEqual(edits("She go to the store.", ""), [])

    def test_cleaned_keeps_the_first_line_without_an_echoed_label(self) -> None:
        self.assertEqual(g.cleaned("Corrected: She goes.\nMore text"), "She goes.")
        self.assertEqual(g.cleaned("  Text: She goes.  "), "She goes.")

    def test_the_follow_up_gates_the_edits_at_the_cutoff(self) -> None:
        def run(text: str, rewrite: str, approval: float) -> tuple[list[str], int]:
            calls = []

            def complete(body: dict) -> dict:
                calls.append(body)
                if body.get("logprobs"):
                    import math

                    top = [{"token": "Yes", "logprob": math.log(approval)}, {"token": "No", "logprob": math.log(1 - approval)}]
                    return {"choices": [{"message": {"content": "Yes"}, "logprobs": {"content": [{"top_logprobs": top}]}}]}
                self.assertEqual(body["messages"][1]["content"], f"Text: {text}")
                self.assertNotIn("response_format", body)
                return {"choices": [{"message": {"content": rewrite}}]}

            found = json.loads(g.check(text, complete, lambda _: False))["edits"]
            return [edit["replacement"] for edit in found], len(calls)

        self.assertEqual(run("She go home.", "She goes home.", 0.7001), (["goes"], 2))
        self.assertEqual(run("She go home.", "She goes home.", 0.69), ([], 2))
        self.assertEqual(run("She goes home.", "She goes home.", 0.9), ([], 1))


if __name__ == "__main__":
    unittest.main()
