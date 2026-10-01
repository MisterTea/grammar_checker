package com.mistertea.grammarchecker

import android.app.UiAutomation
import android.content.Intent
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
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TestName
import org.junit.runner.RunWith

/**
 * Drives the debug overlay over real text fields with a scripted engine:
 * offers, ✓ and ✕, rechecks, carryover, errors and focus changes.
 */
@RunWith(AndroidJUnit4::class)
class OverlaySystemTest {
    @get:Rule val testName = TestName()

    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val device: UiDevice by lazy {
        // UiAutomation otherwise unbinds every other accessibility service.
        Configurator.getInstance().uiAutomationFlags =
            UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES
        UiDevice.getInstance(instrumentation)
    }
    private val context = instrumentation.targetContext
    private val service = "${context.packageName}/.GrammarOverlayAccessibilityService"
    private val engine = FakeEngine(corrections = fixes(RECEIVE, THE))

    @Before
    fun setUp() {
        OverlaySettings.setDebug(context, true)
        GrammarCheckerEngines.factory = { engine }
        shell("settings put secure enabled_accessibility_services null")
        waitFor("the service to disconnect") { GrammarOverlayAccessibilityService.connected == null }
        shell("settings put secure enabled_accessibility_services $service")
        shell("settings put secure accessibility_enabled 1")
        waitFor("the service to connect") { GrammarOverlayAccessibilityService.connected != null }

        device.wakeUp()
        shell("wm dismiss-keyguard")
        context.startActivity(
            Intent(context, OverlayFixtureActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        )
        assertNotNull("No fixture", device.wait(Until.findObject(By.hint(OverlayFixtureActivity.FIRST_HINT)), 30_000))
    }

    @After
    fun tearDown() {
        engine.styleGate.countDown()
        screenshot(testName.methodName)
        shell("settings put secure enabled_accessibility_services null")
        GrammarCheckerEngines.factory = null
        OverlaySettings.setDebug(context, false)
    }

    @Test
    fun correctionsAppearBeforeStyleAndApplyWritesThem() {
        engine.styleGate = CountDownLatch(1)
        engine.style = { text -> editsJson(text, EditSpec("gonna", "going to", "style")) }
        type(first(), "I'm gonna recieve it.")

        assertOffer("receive")
        assertEquals(0, engine.stylesFinished)
        tapApply()
        assertEquals("I'm gonna receive it.", first().text)

        engine.styleGate.countDown()
        assertOffer("going to")
        tapApply()
        assertEquals("I'm going to receive it.", first().text)
        assertNoOffer()
    }

    @Test
    fun showsProgressWhileStyleRuns() {
        engine.styleGate = CountDownLatch(1)
        type(first(), CLEAN)
        assertNotNull(device.wait(Until.findObject(By.textStartsWith("Checking style...")), TIMEOUT))
        engine.styleGate.countDown()
        assertTrue(device.wait(Until.gone(By.textStartsWith("Checking")), TIMEOUT))
    }

    @Test
    fun applyingEveryFixRechecksAndFindsAMissedError() {
        var calls = 0
        engine.corrections = { text -> if (calls++ == 0) fixes(RECEIVE)(text) else fixes(RECEIVE, THE)(text) }
        type(first(), TEXT)

        assertOffer("receive")
        tapApply()
        assertOffer("the")
        tapApply()
        assertEquals("I receive the mail.", first().text)
        waitFor("the last recheck") { engine.checked.size == 3 }
        assertNoOffer()
        assertEquals(listOf(TEXT, "I receive teh mail.", "I receive the mail."), engine.checked.toList())
    }

    @Test
    fun skippedSuggestionsStayHiddenAfterEdits() {
        type(first(), TEXT)
        assertOffer("receive")
        tapSkip()
        assertOffer("the")
        tapSkip()
        assertNoOffer()

        type(first(), "$TEXT Thanks.")
        waitFor("the recheck") { engine.checked.size == 2 }
        assertNull(device.wait(Until.findObject(By.desc(APPLY)), 3_000))
        assertEquals(TEXT + " Thanks.", first().text)
    }

    @Test
    fun editingElsewhereKeepsSuggestions() {
        type(first(), TEXT)
        assertOffer("receive")

        type(first(), "Now $TEXT")
        assertOffer("receive")
        tapApply()
        assertOffer("the")
        tapApply()
        assertEquals("Now I receive the mail.", first().text)
    }

    @Test
    fun editingOverASuggestionDropsIt() {
        type(first(), TEXT)
        assertOffer("receive")

        type(first(), "I recieve tha mail.")
        assertOffer("receive")
        tapApply()
        assertEquals("I receive tha mail.", first().text)
        assertNoOffer()
    }

    @Test
    fun errorsAreShownDismissedAndRecovered() {
        engine.failure = { IllegalStateException("model crashed") }
        type(first(), TEXT)
        assertNotNull(device.wait(Until.findObject(By.text("Error: model crashed")), TIMEOUT))
        assertNull(device.findObject(By.desc(APPLY)))
        tapSkip()
        assertTrue(device.wait(Until.gone(By.text("Error: model crashed")), TIMEOUT))

        engine.failure = { null }
        type(first(), "$TEXT Bye.")
        assertOffer("receive")
    }

    @Test
    fun movingToAnotherFieldHidesSuggestions() {
        type(first(), TEXT)
        assertOffer("receive")
        device.findObject(By.hint(OverlayFixtureActivity.SECOND_HINT)).click()
        assertNoOffer()

        type(second(), "Please recieve it.")
        assertOffer("receive")
        tapApply()
        assertEquals("Please receive it.", second().text)
        assertEquals(TEXT, first().text)
    }

    @Test
    fun leavingTheAppHidesSuggestions() {
        type(first(), TEXT)
        assertOffer("receive")
        device.pressHome()
        assertNoOffer()
    }

    private fun first(): UiObject2 = field(0)

    private fun second(): UiObject2 = field(1)

    private fun field(index: Int): UiObject2 {
        val fields = device.wait(Until.findObjects(By.clazz("android.widget.EditText")), TIMEOUT)
        return fields.sortedBy { it.visibleBounds.top }[index]
    }

    /** Text views only report changes while focused. */
    private fun type(field: UiObject2, text: String) {
        field.click()
        waitFor("the field to take focus") { field.isFocused }
        field.text = text
    }

    /** Waits for an offer whose preview inserts [replacement]. */
    private fun assertOffer(replacement: String) {
        var preview: String? = null
        val deadline = System.currentTimeMillis() + TIMEOUT
        while (System.currentTimeMillis() < deadline) {
            preview = device.findObject(By.desc(APPLY))?.parent
                ?.findObject(By.clazz("android.widget.TextView"))?.text
            if (preview?.contains(replacement) == true) return
            Thread.sleep(200)
        }
        throw AssertionError("No offer of \"$replacement\"; showing \"$preview\"")
    }

    private fun assertNoOffer() {
        assertTrue("An offer is still showing", device.wait(Until.gone(By.desc(APPLY)), TIMEOUT))
    }

    private fun tapApply() = tap(APPLY)

    private fun tapSkip() = tap(SKIP)

    private fun tap(description: String) {
        val button = device.wait(Until.findObject(By.desc(description)), TIMEOUT)
        assertNotNull("No \"$description\" button", button)
        val before = device.findObject(By.desc(APPLY))?.parent
            ?.findObject(By.clazz("android.widget.TextView"))?.text
        button.click()
        // Let the offer update before the next query.
        device.wait(Until.gone(By.text(before ?: "")), 1_000)
        device.waitForIdle()
    }

    private fun waitFor(what: String, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + TIMEOUT
        while (!condition()) {
            if (System.currentTimeMillis() > deadline) throw AssertionError("Timed out waiting for $what")
            Thread.sleep(100)
        }
    }

    private fun screenshot(name: String) {
        val dir = File(context.getExternalFilesDir(null), "system-tests").apply { mkdirs() }
        device.takeScreenshot(File(dir, "$name.png"))
    }

    private fun shell(command: String) {
        instrumentation.getUiAutomation(UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES)
            .executeShellCommand(command).close()
        Thread.sleep(300)
    }

    companion object {
        private const val APPLY = "Apply suggestion"
        private const val SKIP = "Skip suggestion"
        private const val TIMEOUT = 15_000L
        private const val TEXT = "I recieve teh mail."
        private const val CLEAN = "All good here."
        private val RECEIVE = EditSpec("recieve", "receive", "spelling")
        private val THE = EditSpec("teh", "the", "spelling")

        fun fixes(vararg specs: EditSpec): (String) -> String = { text ->
            editsJson(text, *specs.filter { text.contains(it.source) }.toTypedArray())
        }
    }
}
