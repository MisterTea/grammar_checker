package com.mistertea.grammarchecker

import android.app.UiAutomation
import android.content.Intent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.BySelector
import androidx.test.uiautomator.Configurator
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.UiObject2
import androidx.test.uiautomator.Until
import java.io.File
import java.util.regex.Pattern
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
 * The overlay without the debug flag: nothing while checking, a badge once
 * there are suggestions, and a list that applies, dismisses and closes.
 */
@RunWith(AndroidJUnit4::class)
class OverlayBadgeSystemTest {
    @get:Rule val testName = TestName()

    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val device: UiDevice by lazy {
        Configurator.getInstance().uiAutomationFlags =
            UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES
        UiDevice.getInstance(instrumentation)
    }
    private val context = instrumentation.targetContext
    private val service = "${context.packageName}/.GrammarOverlayAccessibilityService"
    private val engine = FakeEngine(corrections = fixes(RECEIVE, THE))

    @Before
    fun setUp() {
        OverlaySettings.setDebug(context, false)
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
    }

    @Test
    fun showsNothingWhileCheckingThenABadgeWithTheCount() {
        engine.corrections = fixes()
        type(first(), TEXT)
        assertNull(device.findObject(By.textStartsWith("Waiting")))
        waitFor("the check") { engine.checked.isNotEmpty() }
        assertNull(device.findObject(By.textStartsWith("Checking")))
        assertNull(device.findObject(BADGE))

        engine.corrections = fixes(RECEIVE, THE)
        type(first(), "$TEXT Thanks.")
        val badge = device.wait(Until.findObject(BADGE), TIMEOUT)
        assertNotNull("No badge", badge)
        assertEquals("$SHOW (2)", badge.contentDescription)
        assertNull(device.findObject(By.textStartsWith("Checking")))
    }

    @Test
    fun theListAppliesAndDismissesAnySuggestion() {
        type(first(), TEXT)
        openList()
        assertEquals("2 suggestions", title())
        tapInRow("the", SuggestionBadgeOverlay.APPLY_SUGGESTION)
        waitFor("the second fix") { first().text == "I recieve the mail." }
        waitFor("one row") { title() == "1 suggestion" }

        tapInRow("receive", SuggestionBadgeOverlay.SKIP_SUGGESTION)
        assertTrue(device.wait(Until.gone(By.desc(SuggestionBadgeOverlay.CLOSE_SUGGESTIONS)), TIMEOUT))
        assertNull(device.findObject(BADGE))
        assertEquals("I recieve the mail.", first().text)
    }

    @Test
    fun closingTheListReturnsToTheBadge() {
        type(first(), TEXT)
        openList()
        device.findObject(By.desc(SuggestionBadgeOverlay.CLOSE_SUGGESTIONS)).click()
        assertNotNull(device.wait(Until.findObject(BADGE), TIMEOUT))
        assertNull(device.findObject(By.desc(SuggestionBadgeOverlay.CLOSE_SUGGESTIONS)))
        assertEquals(TEXT, first().text)
    }

    @Test
    fun turningOnDebugShowsTheStatusBubbleInstead() {
        type(first(), TEXT)
        assertNotNull(device.wait(Until.findObject(BADGE), TIMEOUT))
        OverlaySettings.setDebug(context, true)
        try {
            assertTrue(device.wait(Until.gone(BADGE), TIMEOUT))
            assertNotNull(device.wait(Until.findObject(By.desc("Apply suggestion")), TIMEOUT))
        } finally {
            OverlaySettings.setDebug(context, false)
        }
    }

    private fun openList() {
        val badge = device.wait(Until.findObject(BADGE), TIMEOUT)
        assertNotNull("No badge", badge)
        badge.click()
        assertNotNull(device.wait(Until.findObject(By.desc(SuggestionBadgeOverlay.CLOSE_SUGGESTIONS)), TIMEOUT))
    }

    private fun title(): String? =
        device.findObject(By.textEndsWith("suggestion"))?.text ?: device.findObject(By.textEndsWith("suggestions"))?.text

    /** Taps [button] in the row whose preview contains [replacement]. */
    private fun tapInRow(replacement: String, button: String) {
        val row = device.wait(Until.findObjects(By.desc(button)), TIMEOUT)
            .map { it.parent }
            .firstOrNull { it.findObject(By.clazz("android.widget.TextView").textContains(replacement)) != null }
        assertNotNull("No row offering \"$replacement\"", row)
        row!!.findObject(By.desc(button)).click()
        device.waitForIdle()
    }

    private fun first(): UiObject2 =
        device.wait(Until.findObjects(By.clazz("android.widget.EditText")), TIMEOUT)
            .minBy { it.visibleBounds.top }

    private fun type(field: UiObject2, text: String) {
        field.click()
        waitFor("the field to take focus") { field.isFocused }
        field.text = text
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
        private const val SHOW = SuggestionBadgeOverlay.SHOW_SUGGESTIONS
        private val BADGE: BySelector = By.desc(Pattern.compile(Pattern.quote(SHOW) + ".*"))
        private const val TIMEOUT = 15_000L
        private const val TEXT = "I recieve teh mail."
        private val RECEIVE = EditSpec("recieve", "receive", "spelling")
        private val THE = EditSpec("teh", "the", "spelling")

        fun fixes(vararg specs: EditSpec): (String) -> String = { text ->
            editsJson(text, *specs.filter { text.contains(it.source) }.toTypedArray())
        }
    }
}
