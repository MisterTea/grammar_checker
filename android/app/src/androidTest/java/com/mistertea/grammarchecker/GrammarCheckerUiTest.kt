package com.mistertea.grammarchecker

import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.mistertea.grammarchecker.ui.theme.GrammarCheckerTheme
import org.junit.Rule
import org.junit.Test

class GrammarCheckerUiTest {

    @get:Rule
    val composeRule = createComposeRule()

    private class FakeGrammarChecker : GrammarCheckerEngine {
        override val name: String = "Fake"
        override fun initIfNeeded(): Result<Unit> = Result.success(Unit)
        override fun checkGrammar(text: String): Result<String> {
            return Result.success(text.replace("Hi my name is Jason", "Hi, my name is Jason"))
        }
        override fun close() = Unit
    }

    @Test
    fun grammarSuggestion_isShown() {
        composeRule.setContent {
            GrammarCheckerTheme {
                GrammarCheckerApp(
                    checkerProviders = listOf({ FakeGrammarChecker() })
                )
            }
        }

        composeRule.onNodeWithTag("inputText")
            .performTextInput("Hi my name is Jason")
        composeRule.onNodeWithTag("checkButton").performClick()

        composeRule.waitUntil(timeoutMillis = 5_000) {
            composeRule.onAllNodesWithTag("outputText").fetchSemanticsNodes().isNotEmpty()
        }

        composeRule.onNodeWithTag("outputText")
            .assertTextEquals("Hi, my name is Jason")
    }
}
