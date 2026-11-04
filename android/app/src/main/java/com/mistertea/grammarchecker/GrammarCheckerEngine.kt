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
    val grammar: String = """
        You fix grammar mistakes. Return exactly one compact, single-line JSON object and no prose.
        Only fix sentences that are ungrammatical in standard English: agreement, tense, verb form, articles, pronouns, and word order. If the text is already correct, return {"edits":[]}. Most text is already correct.
        Never fix spelling, punctuation, or style, and never rewrite wording that is already grammatical.

        Examples:
        Text: She go to the library every day.
        {"edits":[{"source":"She go","category":"grammar","rationale":"Subject-verb agreement.","replacement":"She goes","start":0,"length":6,"confidence":0.95}]}
        Text: The number of people who work from home is growing.
        {"edits":[]}
        Text: He has went home already.
        {"edits":[{"source":"has went","category":"grammar","rationale":"Past participle required after has.","replacement":"has gone","start":3,"length":8,"confidence":0.95}]}

        Category is grammar. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """.trimIndent()

    val punctuation: String = """
        You fix punctuation. Return exactly one compact, single-line JSON object and no prose.
        Fix only punctuation that makes a sentence incorrect: comma splices, missing or extra commas that join or split clauses wrongly, a missing comma after an opening interjection or reply (Hey, Hi, Hello, Oh, Well, Yes, No), missing apostrophes in contractions, and missing question marks on direct questions. If the punctuation is already acceptable, return {"edits":[]}. Most text is already correct.
        A comma splice is two complete sentences, or a sentence and a command such as "please call me", joined only by a comma. Replace that comma with a period and capitalize the next word.
        Check the first word of every sentence. An opening interjection is a word such as Hey, Hi, Hello, Oh, Well, Okay, Sure, Yes, or No that starts a sentence and runs straight into the rest of the sentence ("Hi I wanted", "Oh I forgot", "Hey can you"). Add a comma after it. Do not add a comma between a greeting and a name ("Hi Maria", "Hey Sam!"), or when the word is part of a phrase ("No one", "Well done", "Oh no").
        Do not add a period to the end of a sentence. Do not change commas in lists, commas after introductory words ("However,", "When you arrive,", "Sorry,"), commas before a name ("Thanks, Maria"), commas before and, but, or, so, or yet, or quotation style. Never fix spelling, grammar, or wording beyond the capital letter after a new period.

        Examples:
        Text: Zijun has the exams, please visit him.
        {"edits":[{"source":", please","category":"punctuation","rationale":"Comma splice joins two complete sentences.","replacement":". Please","start":19,"length":8,"confidence":0.95}]}
        Text: When you arrive, call me.
        {"edits":[]}
        Text: Yes we can meet tomorrow.
        {"edits":[{"source":"Yes we","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Yes, we","start":0,"length":6,"confidence":0.95}]}
        Text: Oh I missed your call.
        {"edits":[{"source":"Oh I","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Oh, I","start":0,"length":4,"confidence":0.95}]}
        Text: No one has the key.
        {"edits":[]}
        Text: Hey Sam! Can you call me?
        {"edits":[]}
        Text: Thanks for waiting. Sure I can help.
        {"edits":[{"source":"Sure I","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Sure, I","start":20,"length":6,"confidence":0.95}]}
        Text: Its time to leave.
        {"edits":[{"source":"Its","category":"punctuation","rationale":"Contraction needs an apostrophe.","replacement":"It's","start":0,"length":3,"confidence":0.95}]}
        Text: Hi Maria, thanks for the notes.
        {"edits":[]}
        Text: Hello we moved the meeting.
        {"edits":[{"source":"Hello we","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Hello, we","start":0,"length":8,"confidence":0.95}]}
        Text: I finished the draft, and Sam reviewed it.
        {"edits":[]}
        Text: Please send the file, the agenda, and the notes.
        {"edits":[]}
        Text: Where did you put the keys
        {"edits":[{"source":"keys","category":"punctuation","rationale":"A direct question needs a question mark.","replacement":"keys?","start":22,"length":4,"confidence":0.95}]}

        Category is punctuation. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """.trimIndent()

    val spelling: String = """
        You fix spelling mistakes. Return exactly one compact, single-line JSON object and no prose.
        Only replace a word that is misspelled. If every word is spelled correctly, return {"edits":[]}. Most text is already correct.
        Never fix grammar, punctuation, or style, and never replace a correctly spelled word with a synonym.

        Examples:
        Text: She goes to the libary every day.
        {"edits":[{"source":"libary","category":"spelling","rationale":"Misspelling.","replacement":"library","start":16,"length":6,"confidence":0.99}]}
        Text: The number of people who work from home is growing.
        {"edits":[]}
        Text: I recieve teh mail.
        {"edits":[{"source":"recieve","category":"spelling","rationale":"Misspelling.","replacement":"receive","start":2,"length":7,"confidence":0.99},{"source":"teh","category":"spelling","rationale":"Misspelling.","replacement":"the","start":10,"length":3,"confidence":0.99}]}

        Category is spelling. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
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
        - Correct spelling, grammar, or punctuation alone; another checker handles those.
        - Change names, facts, technical terms, or the request itself.

        Rules:
        - "source" is an exact, unique, contiguous substring of the input; use the smallest phrase that carries the tone problem.
        - "start" and "length" are its UTF-16 offset and length.
        - Use category "style". Confidence is your certainty that a careful editor would change the tone.
        - The rationale must mention tone.
    """.trimIndent()
}

/**
 * One model call per pass. Grammar, punctuation, and spelling each return
 * only their own category; style is a separate tone check. Spelling is last
 * among the corrections, so a check can show them before style finishes.
 */
enum class SuggestionPass(val system: String, val categories: Set<String>) {
    GRAMMAR(SuggestionPrompt.grammar, setOf("grammar")),
    PUNCTUATION(SuggestionPrompt.punctuation, setOf("punctuation")),
    SPELLING(SuggestionPrompt.spelling, setOf("spelling")),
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
                "grammar", "punctuation" -> 0.95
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
