package com.mistertea.grammarchecker

import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.ComposeTestRule
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.mistertea.grammarchecker.ui.theme.GrammarCheckerTheme
import java.util.concurrent.CountDownLatch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

class GrammarCheckerUiTest {
    @get:Rule
    val composeRule = createComposeRule()

    private val text = "I'm gonna recieve it."
    private val engine = FakeEngine(
        corrections = { editsJson(it, EditSpec("recieve", "receive", "spelling")) },
        style = { editsJson(it, EditSpec("gonna", "going to", "style")) }
    )

    private fun show(vararg engines: GrammarCheckerEngine) {
        composeRule.setContent {
            GrammarCheckerTheme {
                GrammarCheckerApp(checkerProviders = engines.map { e -> { _ -> e } })
            }
        }
    }

    private fun ComposeTestRule.waitForTag(tag: String) = waitUntil(10_000) {
        onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
    }

    private fun ComposeTestRule.waitForStatus(status: String) = waitUntil(10_000) {
        onAllNodesWithText(status, substring = true).fetchSemanticsNodes().isNotEmpty()
    }

    @Test
    fun showsCorrectionsBeforeStyleThenTheFullResult() {
        engine.styleGate = CountDownLatch(1)
        show(engine)
        composeRule.waitForStatus("Model ready (Engine: Fake)")
        composeRule.onNodeWithTag("checkButton").assertIsNotEnabled()

        composeRule.onNodeWithTag("inputText").performTextInput(text)
        composeRule.onNodeWithTag("checkButton").assertIsEnabled().performClick()
        composeRule.waitForTag("outputText")
        composeRule.onNodeWithTag("outputText").assertTextEquals("I'm gonna receive it.")
        composeRule.onNodeWithText(" Checking...").assertExists()
        composeRule.onNodeWithTag("checkButton").assertIsNotEnabled()

        engine.styleGate.countDown()
        composeRule.waitUntil(10_000) {
            composeRule.onAllNodesWithText("Check Grammar").fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithTag("outputText").assertTextEquals("I'm going to receive it.")
    }

    @Test
    fun fallsBackToTheNextEngine() {
        val broken = FakeEngine(initResult = { Result.failure(IllegalStateException("no AICore")) })
        show(broken, engine)
        composeRule.waitForStatus("Using fallback model")
        composeRule.onNodeWithTag("errorText").assertTextEquals("Fake: no AICore")
    }

    @Test
    fun reportsWhenNoEngineLoads() {
        show(FakeEngine(initResult = { Result.failure(IllegalStateException("no model")) }))
        composeRule.waitForStatus("Model error")
        composeRule.onNodeWithTag("errorText").assertTextEquals("Fake: no model")
    }

    @Test
    fun showsCheckErrors() {
        engine.failure = { IllegalStateException("inference failed") }
        show(engine)
        composeRule.waitForStatus("Model ready")
        composeRule.onNodeWithTag("inputText").performTextInput(text)
        composeRule.onNodeWithTag("checkButton").performClick()
        composeRule.waitForTag("errorText")
        composeRule.onNodeWithTag("errorText").assertTextContains("inference failed")
    }
}

/** The real activity, with its engine from [GrammarCheckerEngines.factory]. */
class MainActivityTest {
    private val engine = FakeEngine(corrections = { editsJson(it, EditSpec("Hi my", "Hi, my")) })

    init {
        GrammarCheckerEngines.factory = { engine }
    }

    @get:Rule
    val composeRule = createAndroidComposeRule<MainActivity>()

    @After
    fun tearDown() {
        GrammarCheckerEngines.factory = null
    }

    @Test
    fun checksTypedText() {
        composeRule.waitUntil(10_000) {
            composeRule.onAllNodesWithText("Model ready", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithText("Open Accessibility Settings").assertExists()
        composeRule.onNodeWithTag("inputText").performTextInput("Hi my name is Jason")
        composeRule.onNodeWithTag("checkButton").performClick()
        composeRule.waitUntil(10_000) {
            composeRule.onAllNodesWithTag("outputText").fetchSemanticsNodes().isNotEmpty()
        }
        composeRule.onNodeWithTag("outputText").assertTextEquals("Hi, my name is Jason")
        assertEquals(listOf("Hi my name is Jason"), engine.checked.toList())
    }
}
