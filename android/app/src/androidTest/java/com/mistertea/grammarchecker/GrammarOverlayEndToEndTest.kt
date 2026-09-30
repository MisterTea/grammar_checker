package com.mistertea.grammarchecker

import android.app.UiAutomation
import android.content.Intent
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.Configurator
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import androidx.test.uiautomator.Until
import java.io.File
import java.util.concurrent.CountDownLatch
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Drives the accessibility overlay in a real text field: corrections must
 * appear before the style pass finishes, and ✓ must write them into the field.
 * Uses AICore when available, otherwise Gemma 4 E2B on the host llama-server.
 */
@RunWith(AndroidJUnit4::class)
class GrammarOverlayEndToEndTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val device: UiDevice by lazy {
        // UiAutomation otherwise unbinds every other accessibility service.
        Configurator.getInstance().uiAutomationFlags =
            UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES
        UiDevice.getInstance(instrumentation)
    }
    private val context = instrumentation.targetContext
    private val service = "${context.packageName}/.GrammarOverlayAccessibilityService"
    private val styleGate = CountDownLatch(1)
    private var hostChecker: HostLlamaGrammarChecker? = null

    @Before
    fun setUp() {
        if (AiCoreGrammarChecker(context).initIfNeeded().isFailure) {
            val url = InstrumentationRegistry.getArguments()
                .getString("llamaUrl", HostLlamaGrammarChecker.DEFAULT_URL)
            val host = HostLlamaGrammarChecker(baseUrl = url, styleGate = styleGate)
            assumeTrue("Neither AICore nor a host llama-server is available", host.initIfNeeded().isSuccess)
            hostChecker = host
            GrammarCheckerEngines.factory = { host }
        } else {
            styleGate.countDown()
        }
        shell("settings put secure enabled_accessibility_services null")
        shell("settings put secure enabled_accessibility_services $service")
        shell("settings put secure accessibility_enabled 1")
    }

    @After
    fun tearDown() {
        styleGate.countDown()
        shell("settings put secure enabled_accessibility_services null")
        GrammarCheckerEngines.factory = null
    }

    @Test
    fun overlayShowsCorrectionsAndApplyWritesThem() {
        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)!!
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TASK or Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(launch)
        val field = device.wait(Until.findObject(By.clazz("android.widget.EditText")), 10_000)
        assertNotNull("No text field", field)
        field.click()
        field.text = SAMPLE

        val apply = waitForApply(timeoutMs = 180_000)
        if (apply == null) screenshot("android-no-overlay")
        assertNotNull("No correction appeared in the overlay", apply)
        hostChecker?.let { assertFalse("Style finished before corrections showed", it.styleFinished) }
        screenshot("android-corrections")

        applyAllPieces(apply!!)
        val corrected = currentText()
        Log.i(TAG, "After corrections: $corrected")
        screenshot("android-corrections-applied")
        assertNotEquals(SAMPLE, corrected)

        // The first pass may miss a fix that the recheck of the edited text finds.
        styleGate.countDown()
        val deadline = System.currentTimeMillis() + 120_000
        while (!hasAllCorrections(currentText()) && System.currentTimeMillis() < deadline) {
            waitForApply(timeoutMs = 10_000)?.let { applyAllPieces(it) }
        }
        val final = currentText()
        Log.i(TAG, "After style: $final")
        screenshot("android-final")
        assertKeepsCorrections(final)
    }

    private fun hasAllCorrections(text: String): Boolean =
        (text.startsWith("They're going") || text.startsWith("They are going")) &&
            FIXES.all { text.contains(it) }

    private fun assertKeepsCorrections(text: String) {
        assertTrue(
            "\"Their going\" was not corrected: $text",
            text.startsWith("They're going") || text.startsWith("They are going")
        )
        for (fix in FIXES) {
            assertTrue("Missing \"$fix\": $text", text.contains(fix))
        }
    }

    private fun waitForApply(timeoutMs: Long): UiObject2? =
        device.wait(Until.findObject(By.desc("Apply suggestion")), timeoutMs)

    private fun applyAllPieces(first: UiObject2) {
        var apply: UiObject2? = first
        repeat(MAX_PIECES) {
            if (apply == null) return
            Log.i(TAG, "Applying piece; field: ${currentText()}")
            apply!!.click()
            apply = device.wait(Until.findObject(By.desc("Apply suggestion")), 3_000)
        }
    }

    private fun currentText(): String =
        device.findObject(By.clazz("android.widget.EditText"))?.text.orEmpty()

    private fun screenshot(name: String) {
        val dir = File(context.getExternalFilesDir(null), "e2e").apply { mkdirs() }
        device.takeScreenshot(File(dir, "$name.png"))
    }

    private fun shell(command: String) {
        instrumentation.getUiAutomation(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES)
            .executeShellCommand(command).close()
        Thread.sleep(500)
    }

    companion object {
        private const val TAG = "OverlayE2E"
        private const val MAX_PIECES = 10
        private const val SAMPLE = "Their going to the libary tomorow."
        private val FIXES = listOf("library", "tomorrow")
    }
}
