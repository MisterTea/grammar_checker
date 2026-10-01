package com.mistertea.grammarchecker

import java.io.File
import java.nio.file.Files
import java.security.MessageDigest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class LiteRtGrammarCheckerTest {
    private class FakeRuntime : LocalModelRuntime {
        val loads = mutableListOf<String>()
        val requests = mutableListOf<Pair<String, String>>()
        var response: (String) -> String = { """{"edits":[]}""" }

        override fun load(modelPath: String): String {
            loads += modelPath
            return "CPU"
        }

        override fun generate(system: String, user: String): String {
            requests += system to user
            return response(system)
        }

        override fun close() = Unit
    }

    private lateinit var directory: File
    private val runtime = FakeRuntime()
    private val bytes = "model".toByteArray()

    @Before
    fun setUp() {
        directory = Files.createTempDirectory("models").toFile()
        File(directory, "model.litertlm").writeBytes(bytes)
    }

    @After
    fun tearDown() {
        directory.deleteRecursively()
    }

    private fun checker(): LiteRtGrammarChecker {
        val sha = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val model = ModelFile("http://unused", "model.litertlm", bytes.size.toLong(), sha)
        return LiteRtGrammarChecker(ModelDownloader(directory, model), runtime)
    }

    @Test
    fun loadsTheDownloadedModelOnce() {
        val checker = checker()
        assertTrue(checker.initIfNeeded().isSuccess)
        assertTrue(checker.initIfNeeded().isSuccess)
        assertEquals(listOf(File(directory, "model.litertlm").absolutePath), runtime.loads)
        assertNull(checker.preparation.value)
    }

    @Test
    fun sendsEachPassWithTheMacOsPromptsAndReportsCorrectionsFirst() {
        runtime.response = { system ->
            if (system == SuggestionPass.CORRECTIONS.system) {
                """{"edits":[{"source":"She go","replacement":"She goes","category":"grammar","confidence":0.97}]}"""
            } else {
                """{"edits":[]}"""
            }
        }
        val checker = checker()
        checker.initIfNeeded()
        var corrections: String? = null
        val result = checker.checkGrammar("She go home.") { corrections = it.revised }
        assertEquals("She goes home.", corrections)
        assertEquals("She goes home.", result.getOrThrow().revised)
        assertEquals(
            SuggestionPass.entries.map { it.system to it.userPrompt("She go home.") },
            runtime.requests
        )
    }

    @Test
    fun checkingBeforeLoadingFails() {
        val result = checker().checkGrammar("She go home.")
        assertEquals("The model is not loaded", result.exceptionOrNull()?.message)
    }

    @Test
    fun anEmptyResponseFails() {
        runtime.response = { "  " }
        val checker = checker()
        checker.initIfNeeded()
        assertEquals(
            "The model returned an empty response",
            checker.checkGrammar("She go home.").exceptionOrNull()?.message
        )
    }
}
