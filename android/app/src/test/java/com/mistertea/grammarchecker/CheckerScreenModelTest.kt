package com.mistertea.grammarchecker

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class CheckerScreenModelTest {
    private val text = "I recieve teh mail."

    private fun TestScope.model(vararg checkers: GrammarCheckerEngine) =
        CheckerScreenModel(checkers.toList(), this, StandardTestDispatcher(testScheduler))

    private fun failing(message: String) = FakeEngine(initResult = { Result.failure(IllegalStateException(message)) })

    @Test
    fun startsUnloaded() = runTest {
        val state = model(FakeEngine()).state.value
        assertEquals("Model not loaded", state.statusText)
        assertEquals("None", state.engineLabel)
    }

    @Test
    fun loadsTheFirstChecker() = runTest(UnconfinedTestDispatcher()) {
        val engine = FakeEngine()
        val model = model(engine)
        model.initialize()
        assertEquals("Model ready", model.state.value.statusText)
        assertEquals("Fake", model.state.value.engineLabel)
        assertNull(model.state.value.errorText)
        assertSame(engine, model.activeChecker)
    }

    @Test
    fun fallsBackAndReportsWhyTheFirstFailed() = runTest(UnconfinedTestDispatcher()) {
        val fallback = FakeEngine()
        val model = model(failing("no AICore"), fallback)
        model.initialize()
        assertEquals("Using fallback model", model.state.value.statusText)
        assertEquals("Fake: no AICore", model.state.value.errorText)
        assertSame(fallback, model.activeChecker)
    }

    @Test
    fun reportsEveryFailureWhenNothingLoads() = runTest(UnconfinedTestDispatcher()) {
        val model = model(failing("one"), failing("two"))
        model.initialize()
        assertEquals("Model error", model.state.value.statusText)
        assertEquals("Fake: one\nFake: two", model.state.value.errorText)
        assertNull(model.check(text))
    }

    @Test
    fun showsCorrectionsThenTheFullResult() = runTest(UnconfinedTestDispatcher()) {
        val engine = FakeEngine(
            corrections = { editsJson(it, EditSpec("recieve", "receive", "spelling")) },
            style = { editsJson(it, EditSpec("I recieve teh mail", "The mail reached me", "style", rationale = "Improves tone.")) }
        )
        val model = model(engine)
        model.initialize()
        val duringStyle = mutableListOf<CheckerScreenModel.UiState>()
        engine.betweenPasses = { duringStyle += model.state.value }

        model.check(text)!!.join()

        assertEquals("I receive teh mail.", duringStyle.single().outputText)
        assertTrue(duringStyle.single().isWorking)
        assertFalse(model.state.value.isWorking)
        assertEquals("I receive teh mail.", model.state.value.outputText)
    }

    @Test
    fun showsCheckErrors() = runTest(UnconfinedTestDispatcher()) {
        val engine = FakeEngine(failure = { IllegalStateException("inference failed") })
        val model = model(engine)
        model.initialize()
        model.check(text)!!.join()
        assertEquals("inference failed", model.state.value.errorText)
        assertFalse(model.state.value.isWorking)
    }

    @Test
    fun ignoresBlankTextAndChecksWhileWorking() = runTest {
        val engine = FakeEngine()
        val model = CheckerScreenModel(listOf(engine), this, StandardTestDispatcher(testScheduler))
        model.initialize()
        assertNull(model.check("  "))
        assertFalse(model.canCheck(""))

        val job = model.check(text)
        assertTrue(model.state.value.isWorking)
        assertNull(model.check(text))
        advanceUntilIdle()
        assertTrue(job!!.isCompleted)
        assertEquals(listOf(text), engine.checked)
    }

    @Test
    fun closeClosesEveryChecker() = runTest {
        val first = FakeEngine()
        val second = FakeEngine()
        model(first, second).close()
        assertTrue(first.closed && second.closed)
    }
}
