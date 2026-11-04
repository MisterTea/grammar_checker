package com.mistertea.grammarchecker

import org.json.JSONException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SuggestionResultTest {
    private val text = "I'm gonna recieve it."
    private val result = SuggestionResult(
        text,
        listOf(
            SuggestionPass.SPELLING to editsJson(text, EditSpec("recieve", "receive", "spelling")),
            SuggestionPass.STYLE to editsJson(text, EditSpec("gonna", "going to", "style"))
        )
    )

    private fun apply(text: String, vararg edits: EditSpec, pass: SuggestionPass? = null): String {
        val responses = if (pass != null) {
            listOf(pass to editsJson(text, *edits))
        } else {
            SuggestionPass.entries.map { candidate ->
                candidate to editsJson(text, *edits.filter { it.category in candidate.categories }.toTypedArray())
            }
        }
        return StructuredSuggestionParser.apply(responses, text)
    }

    @Test
    fun revisedAppliesEveryPass() {
        assertEquals("I'm going to receive it.", result.revised)
    }

    @Test
    fun editsAreTheAcceptedModelEditsInOrder() {
        assertEquals(
            listOf(TextEdit(4, "gonna", "going to"), TextEdit(10, "recieve", "receive")),
            result.edits
        )
    }

    @Test
    fun reviseAppliesOnlyOnePassToEditedText() {
        assertEquals("I'm gonna receive it!", result.revise(SuggestionPass.SPELLING, "I'm gonna recieve it!"))
        assertEquals("I'm going to receive it.", result.revise(SuggestionPass.STYLE, "I'm gonna receive it."))
    }

    @Test
    fun promptsShareACacheablePrefix() {
        for (pass in SuggestionPass.entries) {
            assertEquals(pass.prefix + text, pass.buildPrompt(text))
            assertTrue(pass.prefix.startsWith(pass.system))
            assertEquals("Analyze this text:\n$text", pass.userPrompt(text))
        }
        assertEquals(setOf("grammar"), SuggestionPass.GRAMMAR.categories)
        assertEquals(setOf("punctuation"), SuggestionPass.PUNCTUATION.categories)
        assertEquals(setOf("spelling"), SuggestionPass.SPELLING.categories)
        assertEquals(setOf("style"), SuggestionPass.STYLE.categories)
    }

    @Test
    fun stripsCodeFences() {
        val fenced = "```json\n" + editsJson(text, EditSpec("recieve", "receive", "spelling")) + "\n```"
        assertEquals(
            "I'm gonna receive it.",
            StructuredSuggestionParser.apply(listOf(SuggestionPass.SPELLING to fenced), text)
        )
    }

    @Test
    fun dropsEditsBelowEachCategoryThreshold() {
        assertEquals(text, apply(text, EditSpec("recieve", "receive", "spelling", confidence = 0.97)))
        assertEquals(text, apply(text, EditSpec("I'm", "I am", "grammar", confidence = 0.94)))
        assertEquals(
            text,
            apply(text, EditSpec("gonna", "going to", "style", confidence = 0.89), pass = SuggestionPass.STYLE)
        )
        assertEquals("I am gonna recieve it.", apply(text, EditSpec("I'm", "I am", "grammar", confidence = 0.95)))
    }

    @Test
    fun dropsEmptyAndNoOpEdits() {
        assertEquals(text, apply(text, EditSpec("", "x")))
        assertEquals(text, apply(text, EditSpec("gonna", "gonna")))
    }

    @Test
    fun dropsStyleEditsWithoutAMaterialReason() {
        val edit = EditSpec("gonna", "going to", "style", rationale = "Sounds nicer.")
        assertEquals(text, apply(text, edit, pass = SuggestionPass.STYLE))
    }

    @Test
    fun dropsStyleEditsThatBarelyChangeTheWording() {
        val edit = EditSpec("gonna", "gunna", "style")
        assertEquals(text, apply(text, edit, pass = SuggestionPass.STYLE))
    }

    @Test
    fun dropsStyleEditsThatRewriteMostOfTheText() {
        val long = "This sentence is rude. ".repeat(8).trim()
        val edit = EditSpec(long, "Please reconsider.", "style")
        assertEquals(long, apply(long, edit, pass = SuggestionPass.STYLE))
    }

    @Test
    fun dropsEditsWhoseOffsetsAreFarFromTheSource() {
        val padding = "x".repeat(100)
        val far = "$padding recieve"
        val response = """{"edits":[{"source":"recieve","replacement":"receive","category":"spelling","confidence":0.99,"start":0,"length":7}]}"""
        assertEquals(far, StructuredSuggestionParser.apply(listOf(SuggestionPass.SPELLING to response), far))
    }

    @Test
    fun truncatedPrefixNeedsACompleteEdit() {
        assertNull(StructuredSuggestionParser.truncatedEditsPrefix("""{"edits":[{"source":"a"""))
        assertEquals(
            """{"edits":[{"source":"a \"b\""}]}""",
            StructuredSuggestionParser.truncatedEditsPrefix("""{"edits":[{"source":"a \"b\""},{"so""")
        )
    }

    @Test(expected = JSONException::class)
    fun malformedResponsesThrow() {
        StructuredSuggestionParser.apply(listOf(SuggestionPass.SPELLING to "not json"), text)
    }
}
