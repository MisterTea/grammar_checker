package com.mistertea.grammarchecker

import android.content.Context
import android.util.Log
import com.google.mlkit.genai.common.DownloadStatus
import com.google.mlkit.genai.common.FeatureStatus
import com.google.mlkit.genai.common.GenAiException
import com.google.mlkit.genai.prompt.Generation
import com.google.mlkit.genai.prompt.ModelPreference
import com.google.mlkit.genai.prompt.ModelReleaseStage
import com.google.mlkit.genai.prompt.PromptPrefix
import com.google.mlkit.genai.prompt.TextPart
import com.google.mlkit.genai.prompt.generateContentRequest
import com.google.mlkit.genai.prompt.generationConfig
import com.google.mlkit.genai.prompt.modelConfig
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.runBlocking

/** The parts of the ML Kit Prompt API the checker uses. */
interface PromptClient {
    /** A [FeatureStatus] value. */
    suspend fun status(): Int
    suspend fun download()
    suspend fun warmup()
    suspend fun supportsPrefixCaching(): Boolean

    /**
     * The first candidate's text, or null. Throws [PromptCacheException]
     * when AICore can't use [prefix].
     */
    suspend fun generate(prompt: String, prefix: String?): String?
}

class PromptCacheException(cause: Throwable) : Exception(cause)

class AiCoreGrammarChecker internal constructor(
    private val client: PromptClient
) : GrammarCheckerEngine {
    constructor(@Suppress("UNUSED_PARAMETER") context: Context) : this(MlKitPromptClient())

    private var initialized = false
    private var prefixCaching = false

    override val name: String = "AICore FAST (Gemma 4 E2B, grammar + style)"

    override fun initIfNeeded(): Result<Unit> {
        if (initialized) {
            return Result.success(Unit)
        }
        return runCatching {
            runBlocking {
                when (val status = client.status()) {
                    FeatureStatus.AVAILABLE -> Unit
                    FeatureStatus.DOWNLOADABLE,
                    FeatureStatus.DOWNLOADING -> client.download()
                    FeatureStatus.UNAVAILABLE -> error(
                        "AICore Preview FAST is unavailable on this device."
                    )
                    else -> error("Unexpected AICore status: $status")
                }
                check(client.status() == FeatureStatus.AVAILABLE) {
                    "AICore Preview FAST did not become available."
                }
                client.warmup()
                prefixCaching = runCatching { client.supportsPrefixCaching() }.getOrDefault(false)
            }
            initialized = true
        }
    }

    override fun checkGrammar(
        text: String,
        onCorrections: (SuggestionResult) -> Unit
    ): Result<SuggestionResult> {
        if (text.isBlank()) {
            return Result.success(SuggestionResult(text, emptyList()))
        }
        if (!initialized) {
            return Result.failure(IllegalStateException("AICore is not initialized"))
        }
        return runCatching {
            val responses = mutableListOf<Pair<SuggestionPass, String>>()
            for (pass in SuggestionPass.entries) {
                responses += pass to generate(pass, text)
                if (pass == SuggestionPass.CORRECTIONS) {
                    onCorrections(SuggestionResult(text, responses.toList()))
                }
            }
            SuggestionResult(text, responses)
        }
    }

    private fun generate(pass: SuggestionPass, text: String): String {
        // With prefix caching, AICore reuses the processed instructions and
        // only reads the text; the model sees the same prompt either way.
        if (prefixCaching) {
            try {
                return request(text, pass.prefix)
            } catch (error: PromptCacheException) {
                Log.w(TAG, "Prompt prefix cache failed; sending full prompts", error)
                prefixCaching = false
            }
        }
        return request(pass.buildPrompt(text), null)
    }

    private fun request(prompt: String, prefix: String?): String {
        val structured = runBlocking { client.generate(prompt, prefix) }?.trim().orEmpty()
        check(structured.isNotEmpty()) { "AICore returned an empty response" }
        return structured
    }

    override fun close() {
        // AICore owns the model lifecycle; the Prompt API client has no close method.
    }

    companion object {
        private const val TAG = "AiCoreGrammarChecker"
    }
}

/** AICore Preview FAST through ML Kit. */
private class MlKitPromptClient : PromptClient {
    private val generativeModel = Generation.getClient(
        generationConfig {
            modelConfig = modelConfig {
                releaseStage = ModelReleaseStage.PREVIEW
                preference = ModelPreference.FAST
            }
        }
    )

    override suspend fun status(): Int = generativeModel.checkStatus()

    override suspend fun download() {
        generativeModel.download().collect { status ->
            when (status) {
                is DownloadStatus.DownloadStarted ->
                    Log.i(TAG, "Downloading AICore Preview FAST")
                is DownloadStatus.DownloadProgress ->
                    Log.i(TAG, "Downloaded ${status.totalBytesDownloaded} bytes")
                DownloadStatus.DownloadCompleted ->
                    Log.i(TAG, "AICore Preview FAST download complete")
                is DownloadStatus.DownloadFailed ->
                    throw status.e
            }
        }
    }

    override suspend fun warmup() = generativeModel.warmup()

    override suspend fun supportsPrefixCaching(): Boolean = generativeModel.isCachingFeatureAvailable()

    override suspend fun generate(prompt: String, prefix: String?): String? {
        val response = try {
            generativeModel.generateContent(
                generateContentRequest(TextPart(prompt)) {
                    if (prefix != null) promptPrefix = PromptPrefix(prefix)
                    temperature = 0.0f
                    topK = 20
                    candidateCount = 1
                    maxOutputTokens = MAX_OUTPUT_TOKENS
                    seed = 7
                }
            )
        } catch (error: GenAiException) {
            if (prefix != null && error.errorCode == GenAiException.ErrorCode.CACHE_PROCESSING_ERROR) {
                throw PromptCacheException(error)
            }
            throw error
        }
        return response.candidates.firstOrNull()?.text
    }

    companion object {
        private const val TAG = "AiCoreGrammarChecker"
        private const val MAX_OUTPUT_TOKENS = 512
    }
}
