package com.mistertea.grammarchecker

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The main screen: loads the first checker that initializes and checks typed text. */
class CheckerScreenModel(
    private val checkers: List<GrammarCheckerEngine>,
    private val scope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO
) {
    data class UiState(
        val statusText: String = "Model not loaded",
        val engineLabel: String = "None",
        val errorText: String? = null,
        val outputText: String = "",
        val isWorking: Boolean = false
    )

    private val mutableState = MutableStateFlow(UiState())
    val state: StateFlow<UiState> = mutableState

    var activeChecker: GrammarCheckerEngine? = null
        private set

    /** Tries each checker in order; later ones are fallbacks. */
    suspend fun initialize() {
        mutableState.update { it.copy(statusText = "Preparing model...", errorText = null) }
        val errors = mutableListOf<String>()
        for ((index, checker) in checkers.withIndex()) {
            val progress = scope.launch {
                checker.preparation.collect { step ->
                    if (step != null) mutableState.update { it.copy(statusText = step) }
                }
            }
            val result = withContext(ioDispatcher) { checker.initIfNeeded() }
            progress.cancel()
            if (result.isSuccess) {
                activeChecker = checker
                mutableState.update {
                    it.copy(
                        engineLabel = checker.name,
                        statusText = if (index == 0) "Model ready" else "Using fallback model",
                        errorText = errors.takeIf { e -> e.isNotEmpty() }?.joinToString("\n")
                    )
                }
                return
            }
            errors += "${checker.name}: ${result.exceptionOrNull()?.message ?: "Unknown error"}"
        }
        mutableState.update { it.copy(statusText = "Model error", errorText = errors.joinToString("\n")) }
    }

    fun canCheck(input: String): Boolean = input.isNotBlank() && !state.value.isWorking

    /** Shows the corrections as soon as they arrive, then the full result. */
    fun check(input: String): Job? {
        val checker = activeChecker
        if (!canCheck(input) || checker == null) return null
        mutableState.update { it.copy(isWorking = true, errorText = null, outputText = "") }
        return scope.launch {
            val result = withContext(ioDispatcher) {
                checker.checkGrammar(input) { corrections ->
                    scope.launch { mutableState.update { it.copy(outputText = corrections.revised) } }
                }
            }
            mutableState.update {
                if (result.isSuccess) {
                    it.copy(outputText = result.getOrThrow().revised, isWorking = false)
                } else {
                    it.copy(errorText = result.exceptionOrNull()?.message, isWorking = false)
                }
            }
        }
    }

    fun close() = checkers.forEach { it.close() }
}
