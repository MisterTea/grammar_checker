package com.mistertea.grammarchecker

import android.content.Context
import android.util.Log
import com.google.ai.edge.litertlm.Backend
import com.google.ai.edge.litertlm.Content
import com.google.ai.edge.litertlm.Contents
import com.google.ai.edge.litertlm.ConversationConfig
import com.google.ai.edge.litertlm.Engine
import com.google.ai.edge.litertlm.EngineConfig
import com.google.ai.edge.litertlm.SamplerConfig
import com.google.ai.edge.litertlm.ThinkingConfig
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** Runs a loaded on-device model. */
interface LocalModelRuntime {
    /** Loads [modelPath] and returns the backend it runs on. */
    fun load(modelPath: String): String
    fun generate(system: String, user: String): String
    fun close()
}

/**
 * Gemma 4 E2B in this process through LiteRT-LM, so the overlay can check
 * text while another app is in front. Sends the macOS app's prompts, one
 * model call per pass.
 */
class LiteRtGrammarChecker(
    private val downloader: ModelDownloader,
    private val runtime: LocalModelRuntime
) : GrammarCheckerEngine {
    override val name: String = "Gemma 4 E2B (on device)"

    private val mutablePreparation = MutableStateFlow<String?>(null)
    override val preparation: StateFlow<String?> = mutablePreparation

    private val lock = Any()
    private var loaded = false

    override fun initIfNeeded(): Result<Unit> = synchronized(lock) {
        if (loaded) return Result.success(Unit)
        runCatching {
            val file = downloader.ensure { done, total ->
                mutablePreparation.value =
                    "Downloading Gemma 4 E2B: ${done * 100 / total}% of ${"%.1f".format(total / 1e9)} GB"
            }
            mutablePreparation.value = "Loading Gemma 4 E2B..."
            val backend = runtime.load(file.absolutePath)
            Log.i(TAG, "Loaded ${file.name} on $backend")
            loaded = true
        }.also { mutablePreparation.value = null }
    }

    override fun checkGrammar(
        text: String,
        onCorrections: (SuggestionResult) -> Unit
    ): Result<SuggestionResult> {
        if (text.isBlank()) return Result.success(SuggestionResult(text, emptyList()))
        return runCatching {
            val responses = mutableListOf<Pair<SuggestionPass, String>>()
            for (pass in SuggestionPass.entries) {
                val response = synchronized(lock) {
                    check(loaded) { "The model is not loaded" }
                    runtime.generate(pass.system, pass.userPrompt(text)).trim()
                }
                check(response.isNotEmpty()) { "The model returned an empty response" }
                responses += pass to response
                if (pass == SuggestionPass.CORRECTIONS) {
                    onCorrections(SuggestionResult(text, responses.toList()))
                }
            }
            SuggestionResult(text, responses)
        }
    }

    /** The model stays loaded for the process; the screen and overlay share it. */
    override fun close() = Unit

    companion object {
        private const val TAG = "LiteRtGrammarChecker"
    }
}

/** LiteRT-LM on the GPU, or the CPU where the GPU can't load the model. */
class LiteRtRuntime(private val context: Context) : LocalModelRuntime {
    private var engine: Engine? = null

    override fun load(modelPath: String): String {
        var gpuError: Throwable? = null
        for ((label, backend) in listOf("GPU" to { Backend.GPU() }, "CPU" to { Backend.CPU() })) {
            val candidate = Engine(
                EngineConfig(
                    modelPath = modelPath,
                    backend = backend(),
                    maxNumTokens = MAX_TOKENS,
                    cacheDir = context.cacheDir.path
                )
            )
            try {
                candidate.initialize()
                // A GPU engine can load and still fail on its first message,
                // such as where the device has no OpenCL library.
                engine = candidate
                generate("Reply with OK.", "OK?", maxOutputTokens = 2)
                return label
            } catch (error: Throwable) {
                engine = null
                candidate.close()
                if (gpuError != null) throw error
                gpuError = error
                Log.w("LiteRtRuntime", "GPU backend failed; using the CPU", error)
            }
        }
        error("No backend could load the model")
    }

    override fun generate(system: String, user: String): String =
        generate(system, user, MAX_OUTPUT_TOKENS)

    private fun generate(system: String, user: String, maxOutputTokens: Int): String {
        val engine = checkNotNull(engine) { "The model is not loaded" }
        val config = ConversationConfig(
            systemInstruction = Contents.of(system),
            // Greedy decoding, as macOS runs at temperature 0.
            samplerConfig = SamplerConfig(topK = 1, topP = 1.0, temperature = 1.0, seed = 7),
            maxOutputToken = maxOutputTokens,
            thinkingConfig = ThinkingConfig(enableThinking = false)
        )
        return engine.createConversation(config).use { conversation ->
            conversation.sendMessage(user).contents.contents
                .filterIsInstance<Content.Text>()
                .joinToString("") { it.text }
        }
    }

    override fun close() {
        engine?.close()
        engine = null
    }

    companion object {
        private const val MAX_TOKENS = 4096
        private const val MAX_OUTPUT_TOKENS = 384
    }
}
