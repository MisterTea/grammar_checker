package com.mistertea.grammarchecker

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import android.util.Log
import org.junit.After
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.Assert.assertTrue

@RunWith(AndroidJUnit4::class)
class MediaPipeGrammarCheckerTest {

    private val tag = "MediaPipeGrammarTest"
    private lateinit var checker: MediaPipeGrammarChecker

    @Before
    fun setUp() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        checker = MediaPipeGrammarChecker(context)
    }

    @After
    fun tearDown() {
        checker.close()
    }

    @Test
    fun mediapipeModel_generatesCorrection() {
        val initStartNs = System.nanoTime()
        val initResult = checker.initIfNeeded()
        val initMs = (System.nanoTime() - initStartNs) / 1_000_000.0
        Log.i(tag, "Init phase took ${"%.2f".format(initMs)} ms")
        assumeTrue(
            "LiteRT-LM model missing; add gemma-4-E2B-it.litertlm to app/src/main/assets.",
            initResult.isSuccess
        )

        val startNs = System.nanoTime()
        val result = checker.checkGrammar("Hi my name is Jason")
        val elapsedMs = (System.nanoTime() - startNs) / 1_000_000.0
        Log.i(tag, "LLM phase took ${"%.2f".format(elapsedMs)} ms")
        assertTrue(
            "Model inference failed: ${result.exceptionOrNull()?.message}",
            result.isSuccess
        )

        val output = result.getOrDefault("")
        assertTrue("Output did not mention Jason: $output", output.contains("Jason"))
        assertTrue(
            "Output did not contain expected correction: $output",
            output.contains("Hi, my name is Jason")
        )
    }
}
