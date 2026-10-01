package com.mistertea.grammarchecker

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
    fun changed_word_is_one_piece() {
        val session = PiecewiseDiffSession(
            "Their going to the libary tomorow.",
            "They're going to the library tomorrow.",
            contextMargin = 3
        )

        assertEquals(listOf("They're", "library", "tomorrow"), session.pieces.map { it.replacement })
        assertEquals(DiffOp('-', "Their"), session.pieces.first().previewOps.first())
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

    @Test
    fun fromEdits_offers_each_edit_as_one_piece() {
        val original = "I'm gonna recieve it."
        val session = PiecewiseDiffSession.fromEdits(
            original,
            listOf(TextEdit(4, "gonna", "going to"), TextEdit(10, "recieve", "receive")),
            contextMargin = 3
        )
        assertEquals(listOf("going to", "receive"), session.pieces.map { it.replacement })
        val first = session.pieces[0]
        assertEquals(
            listOf(DiffOp('=', "'m "), DiffOp('-', "gonna"), DiffOp('+', "going to"), DiffOp('=', " re")),
            first.previewOps
        )
        assertTrue(first.leftTrimmed)
        assertTrue(first.rightTrimmed)
        assertEquals("I'm going to recieve it.", session.applyCurrentPiece())
        assertEquals(listOf(TextEdit(13, "recieve", "receive")), session.remainingEdits())
        assertEquals("I'm going to receive it.", session.applyCurrentPiece())
    }

    @Test
    fun pieces_can_be_applied_and_skipped_in_any_order() {
        val session = PiecewiseDiffSession.fromEdits(
            "I'm gonna recieve teh mail.",
            listOf(TextEdit(4, "gonna", "going to"), TextEdit(10, "recieve", "receive"), TextEdit(18, "teh", "the"))
        )
        val (gonna, recieve, teh) = session.pieces
        assertEquals("I'm gonna recieve the mail.", session.apply(teh))
        assertEquals(listOf(gonna, recieve), session.pendingPieces())
        session.skip(recieve)
        assertEquals(listOf(TextEdit(4, "gonna", "going to")), session.remainingEdits())
        assertEquals("I'm going to recieve the mail.", session.apply(gonna))
        assertFalse(session.hasCurrentPiece())
        assertEquals(null, session.apply(gonna))
    }

    @Test
    fun a_later_piece_moves_by_the_earlier_applied_ones() {
        val session = PiecewiseDiffSession.fromEdits(
            "I'm gonna recieve it.",
            listOf(TextEdit(4, "gonna", "going to"), TextEdit(10, "recieve", "receive"))
        )
        val (gonna, recieve) = session.pieces
        session.apply(gonna)
        assertEquals(TextEdit(13, "recieve", "receive"), session.editFor(recieve))
        assertEquals("I'm going to receive it.", session.apply(recieve))
    }

    @Test
    fun fromEdits_leaves_out_edits_larger_than_the_limit() {
        val original = "Hi due to the fact that it rained."
        val session = PiecewiseDiffSession.fromEdits(
            original,
            listOf(TextEdit(0, "Hi", "Hello"), TextEdit(3, "due to the fact that", "because"))
        )
        assertEquals(listOf("Hello"), session.pieces.map { it.replacement })
        assertFalse(session.pieces[0].leftTrimmed)
    }
}
