package com.mistertea.grammarchecker

import android.content.Context
import android.os.Build
import android.util.Log
import com.google.ai.edge.litertlm.Backend
import com.google.ai.edge.litertlm.Content
import com.google.ai.edge.litertlm.ConversationConfig
import com.google.ai.edge.litertlm.Engine
import com.google.ai.edge.litertlm.EngineConfig
import com.google.ai.edge.litertlm.Message
import com.google.ai.edge.litertlm.SamplerConfig
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

class MediaPipeGrammarChecker(private val context: Context) : GrammarCheckerEngine {
    private var engine: Engine? = null
    private var activeBackend: Backend? = null

    override val name: String = "LiteRT-LM (Gemma 4 E2B)"

    override fun initIfNeeded(): Result<Unit> {
        if (engine != null) {
            return Result.success(Unit)
        }
        return try {
            val modelFile = prepareModelFile()
            Log.i(
                TAG,
                "Initializing model on ${Build.MANUFACTURER} ${Build.MODEL} " +
                    "(SDK ${Build.VERSION.SDK_INT})"
            )
            val failures = mutableListOf<String>()
            for (candidateBackend in preferredBackends()) {
                try {
                    val config = EngineConfig(
                        modelPath = modelFile.absolutePath,
                        backend = candidateBackend,
                        maxNumTokens = MAX_NUM_TOKENS,
                        cacheDir = context.cacheDir.absolutePath
                    )
                    engine = Engine(config).also { createdEngine ->
                        createdEngine.initialize()
                        activeBackend = candidateBackend
                        Log.i(TAG, "LiteRT-LM initialized with backend=$activeBackend")
                    }
                    return Result.success(Unit)
                } catch (backendError: Exception) {
                    engine?.close()
                    engine = null
                    failures += "${candidateBackend.name}: ${backendError.message}"
                    Log.w(TAG, "Failed to initialize backend=${candidateBackend.name}", backendError)
                }
            }
            Result.failure(
                IllegalStateException(
                    "Failed to initialize $MODEL_FILENAME. ${failures.joinToString(separator = " | ")}"
                )
            )
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    override fun checkGrammar(text: String): Result<String> {
        if (text.isBlank()) {
            return Result.success(text)
        }
        val activeEngine = engine ?: return Result.failure(IllegalStateException("Model not initialized"))
        return try {
            Log.i(TAG, "Running inference with backend=$activeBackend")
            val response = activeEngine.createConversation(conversationConfig()).use { conversation ->
                extractText(conversation.sendMessage(buildPrompt(text)))
            }.replace('’', '\'').trim()
            val normalizedResponse = if (!text.trimEnd().endsWith(".") && response.endsWith(".")) {
                response.dropLast(1)
            } else {
                response
            }
            Result.success(normalizedResponse)
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    override fun close() {
        engine?.close()
        engine = null
        activeBackend = null
    }

    private fun prepareModelFile(): File {
        val modelsDir = File(context.filesDir, "models")
        if (!modelsDir.exists()) {
            modelsDir.mkdirs()
        }
        val modelFile = File(modelsDir, MODEL_FILENAME)
        if (!modelFile.exists()) {
            copyAssetToFile(MODEL_FILENAME, modelFile)
        }
        return modelFile
    }

    private fun preferredBackends(): List<Backend> {
        return listOf(
            Backend.GPU(),
            Backend.CPU(DEFAULT_CPU_THREADS)
        )
    }

    private fun conversationConfig(): ConversationConfig {
        return ConversationConfig(
            samplerConfig = SamplerConfig(
                topK = 20,
                topP = 0.9,
                temperature = 0.2,
                seed = 7
            )
        )
    }

    private fun extractText(message: Message): String {
        return message.contents.contents
            .mapNotNull { content -> (content as? Content.Text)?.text }
            .joinToString(separator = "")
    }

    private fun copyAssetToFile(assetName: String, target: File) {
        try {
            context.assets.open(assetName).use { input ->
                FileOutputStream(target).use { output ->
                    input.copyTo(output)
                }
            }
        } catch (e: IOException) {
            throw IOException(
                "Missing LiteRT-LM model asset $MODEL_FILENAME. " +
                    "Place the .litertlm file in app/src/main/assets.",
                e
            )
        }
    }

    companion object {
        private const val TAG = "MediaPipeGrammarChecker"
        private const val MODEL_FILENAME = "gemma-4-E2B-it.litertlm"
        private const val DEFAULT_CPU_THREADS = 4
        private const val MAX_NUM_TOKENS = 2048
    }
}
