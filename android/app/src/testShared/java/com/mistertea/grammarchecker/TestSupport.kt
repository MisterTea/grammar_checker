package com.mistertea.grammarchecker

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

/** One model edit; `start` is found from the first occurrence of [source]. */
data class EditSpec(
    val source: String,
    val replacement: String,
    val category: String = "grammar",
    val confidence: Double = 0.99,
    val rationale: String = if (category == "style") "Improves tone." else "Fixes it."
)

fun editsJson(text: String, vararg edits: EditSpec): String {
    val array = JSONArray()
    for (edit in edits) {
        val start = text.indexOf(edit.source)
        array.put(
            JSONObject()
                .put("source", edit.source)
                .put("replacement", edit.replacement)
                .put("category", edit.category)
                .put("confidence", edit.confidence)
                .put("rationale", edit.rationale)
                .put("start", start)
                .put("length", edit.source.length)
        )
    }
    return JSONObject().put("edits", array).toString()
}

const val NO_EDITS = """{"edits":[]}"""

/**
 * Answers each pass with its lambda. [betweenPasses] runs after the
 * corrections were reported and before the style pass, which then waits
 * for [styleGate].
 */
class FakeEngine(
    @Volatile var corrections: (String) -> String = { NO_EDITS },
    @Volatile var style: (String) -> String = { NO_EDITS },
    @Volatile var initResult: () -> Result<Unit> = { Result.success(Unit) },
    @Volatile var failure: ((String) -> Throwable?) = { null }
) : GrammarCheckerEngine {
    override val name: String = "Fake"
    val checked: MutableList<String> = Collections.synchronizedList(mutableListOf())
    @Volatile var initCalls = 0
    @Volatile var closed = false
    @Volatile var betweenPasses: (String) -> Unit = {}
    @Volatile var styleGate = CountDownLatch(0)
    @Volatile var stylesFinished = 0

    override fun initIfNeeded(): Result<Unit> {
        initCalls += 1
        return initResult()
    }

    override fun checkGrammar(
        text: String,
        onCorrections: (SuggestionResult) -> Unit
    ): Result<SuggestionResult> {
        checked += text
        failure(text)?.let { return Result.failure(it) }
        val correctionJSON = corrections(text)
        val responses = SuggestionPass.entries
            .filter { it != SuggestionPass.STYLE }
            .map { it to correctionJSON }
            .toMutableList()
        onCorrections(SuggestionResult(text, responses.toList()))
        betweenPasses(text)
        if (!styleGate.await(2, TimeUnit.MINUTES)) return Result.failure(IllegalStateException("Style was never released"))
        responses += SuggestionPass.STYLE to style(text)
        stylesFinished += 1
        return Result.success(SuggestionResult(text, responses))
    }

    override fun close() {
        closed = true
    }
}

/** A focused text field; the caret sits at the end unless moved. */
class FakeField(text: String = "") : EditableField {
    var text: String = text
        set(value) {
            field = value
            selectionStart = value.length
        }
    var focused = true
    override var selectionStart: Int = text.length
    val writes = mutableListOf<String>()

    override fun currentText(): String? = text.takeIf { focused }

    override fun replaceText(text: String) {
        writes += text
        this.text = text
    }
}
