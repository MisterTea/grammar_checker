package com.mistertea.grammarchecker

import com.google.mlkit.genai.common.FeatureStatus
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AiCoreGrammarCheckerUnitTest {
    private class FakeClient : PromptClient {
        val statuses = ArrayDeque(listOf(FeatureStatus.AVAILABLE))
        var downloads = 0
        var warmups = 0
        var caching = true
        var cacheFails = false
        /** Receives the whole prompt, prefix included. */
        var reply: (String) -> String? = { prompt ->
            if (prompt.startsWith(SuggestionPass.STYLE.system)) NO_EDITS
            else editsJson(prompt.substringAfterLast("Analyze this text:\n"), EditSpec("recieve", "receive", "spelling"))
        }
        val requests = mutableListOf<Pair<String, String?>>()

        override suspend fun status(): Int = if (statuses.size > 1) statuses.removeFirst() else statuses.first()
        override suspend fun download() { downloads += 1 }
        override suspend fun warmup() { warmups += 1 }
        override suspend fun supportsPrefixCaching(): Boolean = caching
        override suspend fun generate(prompt: String, prefix: String?): String? {
            requests += prompt to prefix
            if (prefix != null && cacheFails) throw PromptCacheException(RuntimeException("cache"))
            return reply(prefix?.let { it + prompt } ?: prompt)
        }
    }

    private val client = FakeClient()
    private val checker = AiCoreGrammarChecker(client)
    private val text = "I recieve mail."

    @Test
    fun initializesOnceWhenAvailable() {
        assertTrue(checker.initIfNeeded().isSuccess)
        assertTrue(checker.initIfNeeded().isSuccess)
        assertEquals(1, client.warmups)
        assertEquals(0, client.downloads)
    }

    @Test
    fun downloadsTheModelWhenNeeded() {
        client.statuses.clear()
        client.statuses.addAll(listOf(FeatureStatus.DOWNLOADABLE, FeatureStatus.AVAILABLE))
        assertTrue(checker.initIfNeeded().isSuccess)
        assertEquals(1, client.downloads)
    }

    @Test
    fun failsWhenTheModelNeverBecomesAvailable() {
        client.statuses.clear()
        client.statuses.addAll(listOf(FeatureStatus.DOWNLOADING, FeatureStatus.DOWNLOADING))
        assertEquals(
            "AICore Preview FAST did not become available.",
            checker.initIfNeeded().exceptionOrNull()?.message
        )
    }

    @Test
    fun failsOnUnavailableAndUnknownStatuses() {
        client.statuses[0] = FeatureStatus.UNAVAILABLE
        assertEquals(
            "AICore Preview FAST is unavailable on this device.",
            checker.initIfNeeded().exceptionOrNull()?.message
        )
        client.statuses[0] = 42
        assertEquals("Unexpected AICore status: 42", checker.initIfNeeded().exceptionOrNull()?.message)
    }

    @Test
    fun checkingNeedsInitialization() {
        assertEquals("AICore is not initialized", checker.checkGrammar(text) {}.exceptionOrNull()?.message)
    }

    @Test
    fun blankTextNeedsNoModel() {
        assertEquals("  ", checker.checkGrammar("  ") {}.getOrThrow().revised)
        assertTrue(client.requests.isEmpty())
    }

    @Test
    fun sendsEachPassWithItsCachedPrefix() {
        checker.initIfNeeded()
        var early: String? = null
        val result = checker.checkGrammar(text) { early = it.revised }.getOrThrow()

        assertEquals("I receive mail.", early)
        assertEquals(SuggestionPass.entries.map { text to it.prefix }, client.requests)
        assertEquals("I receive mail.", result.revised)
    }

    @Test
    fun fallsBackToFullPromptsWhenTheCacheFails() {
        client.cacheFails = true
        checker.initIfNeeded()
        checker.checkGrammar(text) {}.getOrThrow()

        assertEquals(
            listOf(
                text to SuggestionPass.CORRECTIONS.prefix,
                SuggestionPass.CORRECTIONS.buildPrompt(text) to null,
                SuggestionPass.STYLE.buildPrompt(text) to null
            ),
            client.requests
        )
    }

    @Test
    fun sendsFullPromptsWithoutCaching() {
        client.caching = false
        checker.initIfNeeded()
        checker.checkGrammar(text) {}
        assertTrue(client.requests.all { (_, prefix) -> prefix == null })
    }

    @Test
    fun emptyResponsesFail() {
        client.reply = { "  " }
        checker.initIfNeeded()
        val result = checker.checkGrammar(text) {}
        assertEquals("AICore returned an empty response", result.exceptionOrNull()?.message)
        client.reply = { null }
        assertFalse(checker.checkGrammar(text) {}.isSuccess)
    }

    @Test
    fun closeIsHarmless() {
        checker.close()
    }
}
