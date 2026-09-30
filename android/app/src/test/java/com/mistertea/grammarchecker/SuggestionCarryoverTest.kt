package com.mistertea.grammarchecker

import org.junit.Assert.assertEquals
import org.junit.Test

class SuggestionCarryoverTest {
    private fun edit(source: String, text: String, replacement: String = "x") =
        TextEdit(text.indexOf(source), source, replacement)

    @Test
    fun applyingOneFixKeepsAndShiftsTheOthers() {
        val old = "Teh cat go to teh store."
        val new = "Teh cat goes to teh store."
        val carried = SuggestionCarryover.carry(
            listOf(edit("Teh", old), edit("go", old), edit("teh", old)),
            old,
            new
        )
        assertEquals(listOf(edit("Teh", new), edit("teh", new)), carried)
    }

    @Test
    fun dropsEditsTheChangeTouchedOrExtended() {
        val old = "She go home now."
        val go = edit("go", old)
        val home = edit("home", old)
        assertEquals(listOf(home.copy(start = home.start + 2)), SuggestionCarryover.carry(listOf(go, home), old, "She goes home now."))
        assertEquals(listOf(go), SuggestionCarryover.carry(listOf(go, home), old, "She go homes now."))
        assertEquals(listOf(go, home.copy(start = home.start + 1)), SuggestionCarryover.carry(listOf(go, home), old, "She go, home now."))
    }

    @Test
    fun carriesAcrossChangesInSeveralPlaces() {
        val old = "Their going to the libary tomorow, lol."
        val new = "They're going to the library tomorow, lol."
        val carried = SuggestionCarryover.carry(
            listOf(edit("tomorow", old, "tomorrow"), edit("lol", old, "")),
            old,
            new
        )
        assertEquals(listOf(edit("tomorow", new, "tomorrow"), edit("lol", new, "")), carried)
    }

    @Test
    fun mergeAddsOnlyNonOverlappingFreshEdits() {
        val text = "She go to teh store."
        val kept = edit("go", text, "goes")
        val fresh = edit("teh", text, "the")
        assertEquals(
            listOf(kept, fresh),
            SuggestionCarryover.merge(listOf(kept), listOf(edit("She go", text, "She goes"), fresh))
        )
    }

    @Test
    fun editsBetweenRoundTrips() {
        val text = "Their going to the libary."
        val revised = "They're going to the library."
        assertEquals(revised, SuggestionCarryover.applyAll(text, SuggestionCarryover.editsBetween(text, revised)))
    }
}
