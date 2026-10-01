package com.mistertea.grammarchecker

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class OverlaySessionTest {
    private val engine = FakeEngine(corrections = fixes(RECEIVE, THE))
    private val field = FakeField()
    private val rendered = mutableListOf<OverlayState>()

    private fun TestScope.session(): OverlaySession = OverlaySession(
        scope = this,
        checker = engine,
        render = { rendered += it },
        ioDispatcher = StandardTestDispatcher(testScheduler)
    ).also { it.focusChanged(field, isNewField = true) }

    private fun OverlaySession.type(text: String) {
        field.text = text
        textChanged()
    }

    /** The service sees ✓'s write as a text change. */
    private fun OverlaySession.tapApply() {
        applyTapped()
        textChanged()
    }

    private fun OverlaySession.offered(): String? = (state as? OverlayState.Offer)?.piece?.replacement

    private fun run(test: suspend TestScope.() -> Unit) = runTest(UnconfinedTestDispatcher(), testBody = test)

    @Test
    fun offersCorrectionsOnceTypingStops() = run {
        val session = session()
        session.type(TEXT)
        assertEquals(OverlayState.Working("Waiting... _${TEXT}_"), session.state)

        advanceTimeBy(OverlaySession.IDLE_DEBOUNCE_MS - 1)
        assertTrue(engine.checked.isEmpty())
        advanceUntilIdle()

        assertEquals(listOf(TEXT), engine.checked)
        assertEquals("receive", session.offered())
        assertEquals(session.state, rendered.last())
    }

    @Test
    fun anOfferListsEverySuggestionAndAnyOneCanBeAppliedOrSkipped() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()
        val (receive, the) = (session.state as OverlayState.Offer).pieces
        assertEquals(listOf("receive", "the"), listOf(receive.replacement, the.replacement))

        session.applyTapped(the)
        session.textChanged()
        assertEquals("I recieve the mail.", field.text)
        assertEquals(listOf("receive"), (session.state as OverlayState.Offer).pieces.map { it.replacement })

        session.skipTapped((session.state as OverlayState.Offer).piece)
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun correctionsAreOfferedWhileStyleRuns() = run {
        val session = session()
        var duringStyle: OverlayState? = null
        engine.betweenPasses = { duringStyle = session.state }
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals("receive", (duringStyle as OverlayState.Offer).piece.replacement)
    }

    @Test
    fun showsCheckingStyleWhenCorrectionsFindNothing() = run {
        val session = session()
        val states = mutableListOf<OverlayState>()
        engine.betweenPasses = { states += session.state }
        session.type(CLEAN)
        advanceUntilIdle()
        assertEquals(listOf(OverlayState.Working("Checking style... _${CLEAN}_")), states)
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun styleEditsJoinTheCorrections() = run {
        engine.style = { text -> editsJson(text, EditSpec("gonna", "going to", "style")) }
        val session = session()
        session.type("I'm gonna recieve it.")
        advanceUntilIdle()

        assertEquals("going to", session.offered())
        session.tapApply()
        assertEquals("receive", session.offered())
        session.tapApply()
        assertEquals("I'm going to receive it.", field.text)
    }

    @Test
    fun applyingEveryPieceWritesTheFieldAndRechecks() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()

        session.tapApply()
        assertEquals("the", session.offered())
        session.tapApply()
        assertEquals(listOf("I receive teh mail.", "I receive the mail."), field.writes)
        advanceUntilIdle()

        assertEquals(listOf(TEXT, "I receive the mail."), engine.checked)
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun recheckFindsAnErrorTheFirstCheckMissed() = run {
        var calls = 0
        engine.corrections = { text -> if (calls++ == 0) fixes(RECEIVE)(text) else fixes(RECEIVE, THE)(text) }
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals("receive", session.offered())

        session.tapApply()
        advanceUntilIdle()
        assertEquals("the", session.offered())
        session.tapApply()
        assertEquals("I receive the mail.", field.text)
    }

    @Test
    fun skippedEditsAreNotOfferedAgain() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()

        session.skipTapped()
        assertEquals("the", session.offered())
        session.skipTapped()
        assertEquals(OverlayState.Hidden, session.state)

        session.type("$TEXT Thanks.")
        advanceUntilIdle()
        assertEquals(2, engine.checked.size)
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun typingOverAnEditDropsItAndKeepsTheOthers() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()

        session.type("I recieve tha mail.")
        assertEquals("receive", session.offered())
        session.tapApply()
        assertEquals("I receive tha mail.", field.text)
        advanceUntilIdle()
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun typingElsewhereShiftsPendingEdits() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()

        session.type("Now $TEXT")
        session.tapApply()
        session.tapApply()
        assertEquals("Now I receive the mail.", field.text)
    }

    @Test
    fun caretAtTheStartSuppressesChecks() = run {
        val session = session()
        field.text = TEXT
        field.selectionStart = 0
        session.textChanged()
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun caretMovingToTheStartDuringTheDelayCancelsTheCheck() = run {
        val session = session()
        session.type(TEXT)
        field.selectionStart = 0
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
    }

    @Test
    fun unchangedTextIsNotCheckedAgain() = run {
        val session = session()
        session.type(CLEAN)
        advanceUntilIdle()
        session.textChanged()
        advanceUntilIdle()
        assertEquals(listOf(CLEAN), engine.checked)
    }

    @Test
    fun blankTextHidesWithoutChecking() = run {
        val session = session()
        session.type("   ")
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun clearingTheFieldDropsOffers() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()
        session.type("")
        assertEquals(OverlayState.Hidden, session.state)
        session.type(TEXT)
        assertEquals(OverlayState.Working("Waiting... _${TEXT}_"), session.state)
    }

    @Test
    fun losingFocusCancelsThePendingCheck() = run {
        val session = session()
        session.type(TEXT)
        advanceTimeBy(1_000)
        session.focusChanged(null, isNewField = true)
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun fieldLosingFocusBeforeTheCheckHides() = run {
        val session = session()
        session.type(TEXT)
        field.focused = false
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun resultsForAPreviousFieldAreDropped() = run {
        val session = session()
        val other = FakeField(TEXT)
        engine.corrections = { text ->
            session.focusChanged(other, isNewField = true)
            fixes(RECEIVE, THE)(text)
        }
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun movingToAnotherFieldClearsOffersButRefocusingKeepsThem() = run {
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()

        session.focusChanged(field, isNewField = false)
        assertEquals("receive", session.offered())
        session.focusChanged(FakeField("Other."), isNewField = true)
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun failedCheckShowsTheErrorAndRecoversOnTheNextEdit() = run {
        engine.failure = { IllegalStateException("model crashed") }
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals(OverlayState.Error("Error: model crashed"), session.state)

        session.skipTapped()
        assertEquals(OverlayState.Hidden, session.state)

        engine.failure = { null }
        session.type("$TEXT Bye.")
        advanceUntilIdle()
        assertEquals("receive", session.offered())
    }

    @Test
    fun failedInitializationIsRetriedOnTheNextCheck() = run {
        engine.initResult = { Result.failure(IllegalStateException("no model")) }
        val session = session()
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals(OverlayState.Error("Error: Failed to initialize Fake"), session.state)

        engine.initResult = { Result.success(Unit) }
        session.type("$TEXT Bye.")
        advanceUntilIdle()
        assertEquals(2, engine.initCalls)
        assertEquals("receive", session.offered())

        session.type("$TEXT Hi.")
        advanceUntilIdle()
        assertEquals(2, engine.initCalls)
    }

    @Test
    fun textTypedDuringACheckGetsItsOwnCheck() = run {
        val session = session()
        var typed = false
        engine.betweenPasses = {
            if (!typed) {
                typed = true
                session.type("$TEXT Bye.")
                assertEquals("receive", session.offered())
            }
        }
        session.type(TEXT)
        advanceUntilIdle()
        assertEquals(listOf(TEXT, "$TEXT Bye."), engine.checked)
        assertEquals("receive", session.offered())
    }

    @Test
    fun typingDuringACheckIntoAnEmptyFieldWaitsForTheCheck() = run {
        val session = session()
        engine.betweenPasses = {
            if (field.text.isNotEmpty()) {
                session.type("")
                assertTrue(session.isWorking)
            }
        }
        session.type(CLEAN)
        advanceUntilIdle()
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun tappingWithNothingOfferedHides() = run {
        val session = session()
        session.applyTapped()
        assertEquals(OverlayState.Hidden, session.state)
        session.skipTapped()
        assertEquals(OverlayState.Hidden, session.state)
    }

    @Test
    fun closeCancelsThePendingCheckAndClosesTheEngine() = run {
        val session = session()
        session.type(TEXT)
        session.close()
        advanceUntilIdle()
        assertTrue(engine.checked.isEmpty())
        assertTrue(engine.closed)
    }

    companion object {
        const val TEXT = "I recieve teh mail."
        const val CLEAN = "All good here."
        val RECEIVE = EditSpec("recieve", "receive", "spelling")
        val THE = EditSpec("teh", "the", "spelling")

        /** Flags each edit whose source is still in the text. */
        fun fixes(vararg specs: EditSpec): (String) -> String = { text ->
            editsJson(text, *specs.filter { text.contains(it.source) }.toTypedArray())
        }
    }
}
