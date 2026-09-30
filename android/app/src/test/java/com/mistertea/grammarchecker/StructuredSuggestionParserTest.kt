package com.mistertea.grammarchecker

import org.junit.Assert.assertEquals
import org.junit.Test

class StructuredSuggestionParserTest {
    @Test
    fun appliesCompleteEditsFromTruncatedResponse() {
        val text = "She go home and he go out."
        val response = """{"edits":[{"start":4,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."},{"start":19,"length":2,"source":"go","replac"""
        assertEquals(
            "She goes home and he go out.",
            corrections(response, text)
        )
    }

    @Test
    fun appliesGrammarAndMaterialStyleEditsFromTheirPasses() {
        val text = "She go due to the fact that it rained."
        val corrections = """
            {"edits":[
              {"start":4,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."}
            ]}
        """.trimIndent()
        val style = """
            {"edits":[
              {"start":7,"length":20,"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Improves concision."}
            ]}
        """.trimIndent()

        assertEquals(
            "She goes because it rained.",
            StructuredSuggestionParser.apply(
                listOf(SuggestionPass.CORRECTIONS to corrections, SuggestionPass.STYLE to style),
                text
            )
        )
    }

    @Test
    fun ignoresCategoriesOutsideEachPass() {
        val text = "She go due to the fact that it rained."
        val corrections = """
            {"edits":[{"start":7,"length":20,"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Improves concision."}]}
        """.trimIndent()
        val style = """
            {"edits":[{"start":4,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."}]}
        """.trimIndent()

        assertEquals(
            text,
            StructuredSuggestionParser.apply(
                listOf(SuggestionPass.CORRECTIONS to corrections, SuggestionPass.STYLE to style),
                text
            )
        )
    }

    @Test
    fun correctionsWinOverlapsWithStyle() {
        val text = "She go due to the fact that it rained."
        val corrections = """
            {"edits":[{"start":4,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."}]}
        """.trimIndent()
        val style = """
            {"edits":[{"start":0,"length":27,"source":"She go due to the fact that","replacement":"Because","category":"style","confidence":0.95,"rationale":"Improves concision."}]}
        """.trimIndent()

        assertEquals(
            "She goes due to the fact that it rained.",
            StructuredSuggestionParser.apply(
                listOf(SuggestionPass.STYLE to style, SuggestionPass.CORRECTIONS to corrections),
                text
            )
        )
    }

    @Test
    fun rejectsOptionalStyleSynonym() {
        val text = "The quick fox."
        val response = """
            {"edits":[
              {"start":4,"length":5,"source":"quick","replacement":"rapid","category":"style","confidence":0.99,"rationale":"Alternative wording."}
            ]}
        """.trimIndent()

        assertEquals(text, corrections(response, text))
    }

    @Test
    fun locatesOffsetlessEditByUniqueSource() {
        val text = "🙂 She go home."
        val response = """
            {"edits":[{"source":"She go","replacement":"She goes","category":"grammar","confidence":0.95,"rationale":"Fixes agreement."}]}
        """.trimIndent()

        assertEquals("🙂 She goes home.", corrections(response, text))
    }

    @Test
    fun rejectsOffsetlessEditWithAmbiguousSource() {
        val text = "the cat saw the dog."
        val response = """
            {"edits":[{"source":"the","replacement":"a","category":"grammar","confidence":0.95,"rationale":"Fixes article."}]}
        """.trimIndent()

        assertEquals(text, corrections(response, text))
    }

    @Test
    fun usesUtf16OffsetsForEmoji() {
        val text = "🙂 She go home."
        val response = """
            {"edits":[
              {"start":7,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."}
            ]}
        """.trimIndent()

        assertEquals(
            "🙂 She goes home.",
            corrections(response, text)
        )
    }

    @Test
    fun appliesStyleEditsToTextWithAcceptedCorrections() {
        val result = SuggestionResult(
            "She go due to the fact that it rained.",
            listOf(
                SuggestionPass.CORRECTIONS to """{"edits":[{"start":4,"length":2,"source":"go","replacement":"goes","category":"grammar","confidence":0.95,"rationale":"Corrects agreement."}]}""",
                SuggestionPass.STYLE to """{"edits":[{"start":7,"length":20,"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Improves concision."}]}"""
            )
        )

        assertEquals("She goes because it rained.", result.revised)
        assertEquals(
            "She goes because it rained.",
            result.revise(SuggestionPass.STYLE, "She goes due to the fact that it rained.")
        )
    }

    private fun corrections(response: String, text: String): String =
        StructuredSuggestionParser.apply(listOf(SuggestionPass.CORRECTIONS to response), text)
}
