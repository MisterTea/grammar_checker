package com.mistertea.grammarchecker

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.json.JSONException
import org.json.JSONObject

interface GrammarCheckerEngine {
    val name: String

    /** What [initIfNeeded] is doing, such as download progress, while it runs. */
    val preparation: StateFlow<String?> get() = idle

    fun initIfNeeded(): Result<Unit>

    /**
     * Runs every [SuggestionPass] in order. [onCorrections] receives the
     * spelling and grammar result before the style pass starts.
     */
    fun checkGrammar(
        text: String,
        onCorrections: (SuggestionResult) -> Unit = {}
    ): Result<SuggestionResult>

    fun close()
}

private val idle: StateFlow<String?> = MutableStateFlow(null)

object GrammarCheckerEngines {
    /** Overrides engine selection in instrumented tests. */
    @Volatile
    var factory: ((Context) -> GrammarCheckerEngine)? = null

    @Volatile
    private var onDevice: LiteRtGrammarChecker? = null

    /**
     * Debug builds on an emulator use the faster host llama-server. Elsewhere
     * the screen and the overlay share one on-device model.
     */
    fun create(context: Context): GrammarCheckerEngine =
        factory?.invoke(context) ?: if (isDebuggable(context) && isEmulator()) {
            HostLlamaGrammarChecker()
        } else {
            onDevice(context.applicationContext)
        }

    private fun onDevice(context: Context): LiteRtGrammarChecker = synchronized(this) {
        onDevice ?: LiteRtGrammarChecker(
            ModelDownloader(context.filesDir, ModelFile.gemma4E2B),
            LiteRtRuntime(context)
        ).also { onDevice = it }
    }

    private fun isDebuggable(context: Context): Boolean =
        (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0

    fun isEmulator(): Boolean =
        Build.HARDWARE in setOf("goldfish", "ranchu") ||
            Build.FINGERPRINT.startsWith("generic") ||
            Build.PRODUCT.startsWith("sdk") ||
            Build.MODEL.contains("Emulator") ||
            Build.MODEL.contains("Android SDK built for")
}

/** Raw model responses for [text], applied on demand. */
class SuggestionResult(
    val text: String,
    private val responses: List<Pair<SuggestionPass, String>>
) {
    /** The accepted edits on [text], in order and not overlapping. */
    val edits: List<TextEdit> by lazy { StructuredSuggestionParser.edits(responses, text) }
    val revised: String by lazy { SuggestionCarryover.applyAll(text, edits) }

    /**
     * Applies only [pass]'s edits to [current], which may already contain
     * accepted edits; edits whose source no longer matches are dropped.
     */
    fun revise(pass: SuggestionPass, current: String): String =
        StructuredSuggestionParser.apply(responses.filter { it.first == pass }, current)
}

object SuggestionPrompt {
    val corrections: String = """
        You fix spelling and grammar mistakes. Return exactly one compact, single-line JSON object and no prose.
        Only fix words that are misspelled or sentences that are ungrammatical in standard English. If the text is already correct, return {"edits":[]}. Most text is already correct.
        Never rewrite correct wording, change tense or number that is already correct, or improve style.

        Examples:
        Text: She go to the libary every day.
        {"edits":[{"source":"She go","category":"grammar","rationale":"Subject-verb agreement.","replacement":"She goes","start":0,"length":6,"confidence":0.95},{"source":"libary","category":"spelling","rationale":"Misspelling.","replacement":"library","start":13,"length":6,"confidence":0.99}]}
        Text: The number of people who work from home is growing.
        {"edits":[]}
        Text: These problems are among the crucial issues that companies face.
        {"edits":[]}
        Text: He has went home already.
        {"edits":[{"source":"has went","category":"grammar","rationale":"Past participle required after has.","replacement":"has gone","start":3,"length":8,"confidence":0.95}]}

        Categories are spelling and grammar. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """.trimIndent()

    val style: String = """
        You are a professional copy editor who checks tone. Return exactly one compact, single-line JSON object and no prose.

        Return {"edits":[]} when the text is courteous, even if it is casual or direct. Most text needs no edit.
        Otherwise return exactly one edit using this schema:
        {"edits":[{"start":0,"length":16,"source":"This is nonsense","replacement":"I disagree with this","category":"style","confidence":0.95,"rationale":"Replaces a dismissive remark to improve tone."}]}

        Suggest an edit only for a clear tone problem:
        - Rude, sarcastic, condescending, dismissive, or accusatory wording, such as "Why on earth would you", "Do you not see that?", "What's the point?", or "Obviously you didn't read it".
        - Slang or text-speak that reads as unprofessional, such as "gonna", "kinda", "lol", "wtvr", "u", or shouting in all caps.

        Do not:
        - Rewrite ordinary questions or requests. "Where did you find that?", "Have you tried X?", and "Did you need Y?" are already polite; do not turn them into "Could you..." phrasing.
        - Flag friendly greetings, thanks, apologies, or emoticons.
        - Correct spelling or grammar alone; another checker handles those.
        - Change names, facts, technical terms, or the request itself.

        Rules:
        - "source" is an exact, unique, contiguous substring of the input; use the smallest phrase that carries the tone problem.
        - "start" and "length" are its UTF-16 offset and length.
        - Use category "style". Confidence is your certainty that a careful editor would change the tone.
        - The rationale must mention tone.
    """.trimIndent()
}

/**
 * One model call per pass. Each pass contributes only its own categories:
 * rule-first corrections for spelling and grammar, and a separate
 * tone prompt for style.
 */
enum class SuggestionPass(val system: String, val categories: Set<String>) {
    CORRECTIONS(SuggestionPrompt.corrections, setOf("spelling", "grammar")),
    STYLE(SuggestionPrompt.style, setOf("style"));

    /** The fixed part of every request, cacheable as a prompt prefix. */
    val prefix: String = "$system\n\nAnalyze this text:\n"

    fun buildPrompt(text: String): String = prefix + text

    /** User turn sent after [system], matching the macOS request. */
    fun userPrompt(text: String): String = "Analyze this text:\n$text"
}

object StructuredSuggestionParser {
    /**
     * Closes `{"edits":[...` after its last complete edit object. Error-dense
     * text can exhaust the output-token limit mid-edit; the complete edits
     * before the cut are still usable.
     */
    fun truncatedEditsPrefix(text: String): String? {
        var depth = 0
        var inString = false
        var escaped = false
        var lastEditEnd = -1
        for ((index, character) in text.withIndex()) {
            if (inString) {
                when {
                    escaped -> escaped = false
                    character == '\\' -> escaped = true
                    character == '"' -> inString = false
                }
            } else when (character) {
                '"' -> inString = true
                '{', '[' -> depth++
                '}', ']' -> {
                    depth--
                    if (character == '}' && depth == 2) lastEditEnd = index
                }
            }
        }
        return if (lastEditEnd < 0) null else text.substring(0, lastEditEnd + 1) + "]}"
    }

    private fun parse(response: String): List<JSONObject> {
        val value = response.trim()
            .replace(Regex("^```(?:json)?\\s*|\\s*```$"), "")
        val envelope = try {
            JSONObject(value)
        } catch (error: JSONException) {
            JSONObject(truncatedEditsPrefix(value) ?: throw error)
        }
        val edits = envelope.getJSONArray("edits")
        return (0 until edits.length()).mapNotNull(edits::optJSONObject)
    }

    /**
     * Applies each pass's edits in its own categories; corrections claim
     * their ranges before any style edit.
     */
    fun apply(responses: List<Pair<SuggestionPass, String>>, text: String): String =
        SuggestionCarryover.applyAll(text, edits(responses, text))

    /** The edits [apply] makes, sorted by position. */
    fun edits(responses: List<Pair<SuggestionPass, String>>, text: String): List<TextEdit> {
        val proposed = responses.flatMap { (pass, response) ->
            parse(response).filter { it.optString("category") in pass.categories }
        }.sortedBy { if (it.optString("category") == "style") 1 else 0 }
        val accepted = mutableListOf<TextEdit>()
        val occupied = mutableListOf<IntRange>()
        for (raw in proposed) {
            val category = raw.optString("category")
            val confidence = raw.optDouble("confidence", 0.0)
            val threshold = when (category) {
                "spelling" -> 0.98
                "grammar" -> 0.95
                "style" -> 0.90
                else -> continue
            }
            if (confidence < threshold) continue
            val source = raw.optString("source")
            val replacement = raw.optString("replacement")
            if (source.isEmpty() || source == replacement) continue

            val declaredStart = raw.optInt("start", -1)
            val declaredLength = raw.optInt("length", -1)
            val exactDeclared = declaredStart >= 0 &&
                declaredLength >= 0 &&
                declaredStart + declaredLength <= text.length &&
                text.substring(declaredStart, declaredStart + declaredLength) == source
            val resolvedStart = if (exactDeclared) {
                declaredStart
            } else {
                // Offsets are optional; without them the unique source locates the edit.
                val first = text.indexOf(source)
                if (first < 0 || text.indexOf(source, first + 1) >= 0 ||
                    (declaredStart >= 0 && kotlin.math.abs(first - declaredStart) > 64)
                ) continue
                first
            }
            val resolvedEnd = resolvedStart + source.length
            val range = resolvedStart until resolvedEnd.coerceAtLeast(resolvedStart + 1)
            if (occupied.any { existing ->
                    range.first <= existing.last && existing.first <= range.last
                }
            ) continue
            val rationale = raw.optString("rationale")
            if (category == "style" &&
                !isMaterialStyleEdit(source, replacement, rationale, text.length)
            ) continue
            accepted += TextEdit(resolvedStart, source, replacement)
            occupied += range
        }
        return accepted.sortedBy { it.start }
    }

    private fun isMaterialStyleEdit(
        source: String,
        replacement: String,
        rationale: String,
        totalLength: Int
    ): Boolean {
        if (source.length > maxOf(120, totalLength / 3)) return false
        val reason = rationale.lowercase()
        val materialReasons = listOf(
            "clar", "concise", "concision", "ambigu", "redundan",
            "wordy", "wordi", "tone", "repetition", "specific", "direct",
            "coher", "structure"
        )
        if (materialReasons.none(reason::contains)) return false
        val sourceWords = source.split(Regex("\\s+")).filter(String::isNotEmpty)
        val replacementWords = replacement.split(Regex("\\s+")).filter(String::isNotEmpty)
        val removedCharacters = maxOf(0, source.length - replacement.length)
        return sourceWords.size != replacementWords.size ||
            removedCharacters >= 5 ||
            source.length >= 24
    }
}
