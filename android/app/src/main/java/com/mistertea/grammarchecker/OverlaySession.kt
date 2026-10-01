package com.mistertea.grammarchecker

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The focused text field, as the overlay sees it. */
interface EditableField {
    /**
     * The field's current text, or null once it is no longer a focused,
     * visible, editable field.
     */
    fun currentText(): String?

    val selectionStart: Int

    fun replaceText(text: String)
}

/** What the overlay bubble shows. */
sealed interface OverlayState {
    data object Hidden : OverlayState
    data class Working(val status: String) : OverlayState
    /** [pieces] are every pending suggestion; [piece] is the first. */
    data class Offer(val pieces: List<DiffPiece>) : OverlayState {
        val piece: DiffPiece get() = pieces.first()
    }
    data class Error(val message: String) : OverlayState
}

/**
 * The overlay's checking and offer logic for one focused field at a time.
 * Checks run [debounceMs] after typing stops; corrections are offered as soon
 * as they arrive, and the style edits join them when the check finishes.
 */
class OverlaySession(
    private val scope: CoroutineScope,
    private val checker: GrammarCheckerEngine,
    private val render: (OverlayState) -> Unit,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val debounceMs: Long = IDLE_DEBOUNCE_MS
) {
    companion object {
        const val IDLE_DEBOUNCE_MS = 2_000L
        private const val DIFF_CONTEXT_MARGIN = 6
    }

    var state: OverlayState = OverlayState.Hidden
        private set

    private var focused: EditableField? = null
    private var checkerInitialized = false
    var isWorking = false
        private set
    private var pendingCheck: Job? = null
    private var lastCheckedInput: String? = null
    /**
     * Pieces offered for the field. Each check only adds to them; they leave
     * when a change touches them, they are applied or skipped, or focus moves.
     */
    private var diffSession: PiecewiseDiffSession? = null
    /** Advances when focus moves, so a check never offers edits to another field. */
    private var focusGeneration = 0
    /** Skipped edits, relative to [skippedText]. */
    private var skippedEdits: List<TextEdit> = emptyList()
    private var skippedText: String? = null

    /** The field that has focus now, or null; [isNewField] when it isn't the previous one. */
    fun focusChanged(field: EditableField?, isNewField: Boolean) {
        if (field == null) {
            pendingCheck?.cancel()
            isWorking = false
            focused = null
            lastCheckedInput = null
            clearOffers()
            show(OverlayState.Hidden)
            return
        }
        if (isNewField) {
            clearOffers()
            show(OverlayState.Hidden)
        }
        focused = field
    }

    fun textChanged() {
        val field = focused
        val latestText = textOf(field)
        if (latestText == null) {
            if (isWorking) return
            pendingCheck?.cancel()
            lastCheckedInput = null
            clearOffers()
            show(OverlayState.Hidden)
            return
        }
        diffSession?.let { session ->
            if (latestText != session.workingText) {
                offer(latestText)
                showOffers()
            }
        }
        if (isWorking) return
        if (shouldSuppressCheck(field)) {
            pendingCheck?.cancel()
            showOffers()
            return
        }
        if (latestText == lastCheckedInput) return

        if (!hasOffer()) show(working("Waiting...", field))
        pendingCheck?.cancel()
        pendingCheck = scope.launch { check() }
    }

    private suspend fun check() {
        delay(debounceMs)
        val field = focused
        val originalText = textOf(field)
        if (originalText == null) {
            clearOffers()
            show(OverlayState.Hidden)
            return
        }
        if (shouldSuppressCheck(field) || originalText == lastCheckedInput) {
            showOffers()
            return
        }

        isWorking = true
        val generation = focusGeneration
        if (!hasOffer()) show(working("Checking...", field))

        val result = withContext(ioDispatcher) {
            if (!checkerInitialized) {
                checkerInitialized = checker.initIfNeeded().isSuccess
            }
            if (!checkerInitialized) {
                return@withContext Result.failure(
                    IllegalStateException("Failed to initialize ${checker.name}")
                )
            }
            checker.checkGrammar(originalText) { corrections ->
                scope.launch { if (generation == focusGeneration) offerResult(corrections) }
            }
        }

        isWorking = false
        val current = textOf(focused)
        if (generation != focusGeneration || current == null) {
            showOffers()
            return
        }
        if (current == originalText) lastCheckedInput = originalText

        if (result.isSuccess) {
            offerResult(result.getOrThrow())
        } else if (!hasOffer()) {
            show(OverlayState.Error("Error: ${result.exceptionOrNull()?.message ?: "Unknown error"}"))
        }
        // Text typed during the check gets its own check.
        if (current != lastCheckedInput) textChanged()
    }

    /** Applies [piece], or the first offered piece. */
    fun applyTapped(piece: DiffPiece? = null) {
        val session = diffSession
        val target = piece ?: session?.currentPiece()
        val updated = target?.let { session?.apply(it) }
        if (updated == null) {
            showOffers()
            return
        }
        focused?.replaceText(updated)
        showOffers()
        // Apps don't always report the write, and it needs a recheck.
        textChanged()
    }

    /** Skips [piece] or the first offered piece, or dismisses an error. */
    fun skipTapped(piece: DiffPiece? = null) {
        val session = diffSession ?: run {
            show(OverlayState.Hidden)
            return
        }
        val target = piece ?: session.currentPiece() ?: return showOffers()
        session.editFor(target)?.let { skipped ->
            val text = session.workingText
            skippedEdits = skippedText?.let { SuggestionCarryover.carry(skippedEdits, it, text) }.orEmpty() + skipped
            skippedText = text
        }
        session.skip(target)
        showOffers()
    }

    fun close() {
        pendingCheck?.cancel()
        checker.close()
    }

    private fun textOf(field: EditableField?): String? =
        field?.currentText()?.trim()?.takeIf { it.isNotEmpty() }

    private fun shouldSuppressCheck(field: EditableField?): Boolean =
        field == null || field.selectionStart == 0

    private fun hasOffer(): Boolean = diffSession?.hasCurrentPiece() == true

    private fun clearOffers() {
        focusGeneration += 1
        diffSession = null
        skippedEdits = emptyList()
        skippedText = null
    }

    /**
     * Offers, for the field's [text], the pending pieces carried from its
     * previous text plus [fresh] edits computed for [freshText], leaving out
     * edits the user skipped.
     */
    private fun offer(text: String, fresh: List<TextEdit> = emptyList(), freshText: String = text) {
        val pending = diffSession?.let {
            SuggestionCarryover.carry(it.remainingEdits(), it.workingText, text)
        }.orEmpty()
        skippedEdits = skippedText?.let { SuggestionCarryover.carry(skippedEdits, it, text) }.orEmpty()
        skippedText = text
        val added = SuggestionCarryover.carry(fresh, freshText, text).filterNot { it in skippedEdits }
        val edits = SuggestionCarryover.merge(pending, added)
        diffSession = PiecewiseDiffSession.fromEdits(text, edits, contextMargin = DIFF_CONTEXT_MARGIN)
            .takeIf { it.hasCurrentPiece() }
    }

    /** Adds a check's edits, as far as the field hasn't changed them since. */
    private fun offerResult(result: SuggestionResult) {
        val current = textOf(focused) ?: return
        offer(current, result.edits, result.text)
        showOffers()
    }

    private fun showOffers() {
        val pieces = diffSession?.pendingPieces().orEmpty()
        show(
            when {
                pieces.isNotEmpty() -> OverlayState.Offer(pieces)
                isWorking -> working("Checking style...", focused)
                else -> OverlayState.Hidden
            }
        )
    }

    private fun working(status: String, field: EditableField?): OverlayState {
        if (textOf(field) == null) return OverlayState.Hidden
        return OverlayState.Working("$status _${field?.currentText()}_")
    }

    private fun show(newState: OverlayState) {
        state = newState
        render(newState)
    }
}
