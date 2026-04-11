package com.mistertea.grammarchecker

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PiecewiseDiffSessionTest {
    private val original = "I has a dog and she go home but we is late."
    private val corrected = "I have a dog and she goes home but we are late."

    @Test
    fun diff_is_split_into_three_pieces_for_sample_text() {
        val session = PiecewiseDiffSession(original, corrected, contextMargin = 3)

        assertEquals(3, session.pieces.size)
    }

    @Test
    fun each_piece_has_at_most_three_unedited_chars_of_context_per_side() {
        val session = PiecewiseDiffSession(original, corrected, contextMargin = 3)

        session.pieces.forEach { piece ->
            val leftContextLength = piece.previewOps.firstOrNull()
                ?.takeIf { it.type == '=' }
                ?.text
                ?.length
                ?: 0
            val rightContextLength = piece.previewOps.lastOrNull()
                ?.takeIf { it.type == '=' }
                ?.text
                ?.length
                ?: 0

            assertTrue(leftContextLength <= 3)
            assertTrue(rightContextLength <= 3)
        }
    }

    @Test
    fun apply_all_parts_results_in_full_correction() {
        val session = PiecewiseDiffSession(original, corrected, contextMargin = 3)

        while (session.hasCurrentPiece()) {
            session.applyCurrentPiece()
        }

        assertEquals(corrected, session.workingText)
    }

    @Test
    fun skip_first_then_apply_rest_keeps_first_issue_and_applies_remaining() {
        val session = PiecewiseDiffSession(original, corrected, contextMargin = 3)

        session.skipCurrentPiece()
        while (session.hasCurrentPiece()) {
            session.applyCurrentPiece()
        }

        assertEquals("I has a dog and she goes home but we are late.", session.workingText)
    }

    @Test
    fun apply_first_skip_second_apply_third_matches_expected_mixed_result() {
        val session = PiecewiseDiffSession(original, corrected, contextMargin = 3)

        session.applyCurrentPiece()
        session.skipCurrentPiece()
        session.applyCurrentPiece()

        assertEquals("I have a dog and she go home but we are late.", session.workingText)
    }

    @Test
    fun edits_larger_than_twenty_characters_are_skipped_from_pieces() {
        val originalText = "A 1234567890123456789012345 B teh C"
        val correctedText = "A Z B the C"
        val session = PiecewiseDiffSession(originalText, correctedText, contextMargin = 3, maxEditChars = 20)

        session.pieces.forEach { piece ->
            val removedLength = piece.originalEnd - piece.originalStart
            val editSize = removedLength + piece.replacement.length
            assertTrue(editSize <= 20)
        }
        while (session.hasCurrentPiece()) {
            session.applyCurrentPiece()
        }
        assertEquals("A 1234567890123456789012345 B the C", session.workingText)
    }
}
