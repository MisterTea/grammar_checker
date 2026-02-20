package com.mistertea.grammarchecker

import android.content.Context
import android.os.Build
import android.util.Log
import com.google.mediapipe.tasks.genai.llminference.LlmInference
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

class MediaPipeGrammarChecker(private val context: Context) : GrammarCheckerEngine {
    private var llm: LlmInference? = null
    private var activeBackend: LlmInference.Backend? = null

    override val name: String = "MediaPipe LLM Inference"

    override fun initIfNeeded(): Result<Unit> {
        if (llm != null) {
            return Result.success(Unit)
        }
        return try {
            val modelFile = prepareModelFile()
            val preferGpu = MODEL_FILENAME.startsWith("Gemma3", ignoreCase = true)
            val requestedBackend = if (preferGpu) LlmInference.Backend.GPU else LlmInference.Backend.CPU
            val options = LlmInference.LlmInferenceOptions.builder()
                .setModelPath(modelFile.absolutePath)
                .setPreferredBackend(requestedBackend)
                .build()
            Log.i(
                TAG,
                "Initializing model on ${Build.MANUFACTURER} ${Build.MODEL} " +
                    "(SDK ${Build.VERSION.SDK_INT}), requested backend=$requestedBackend"
            )
            llm = try {
                LlmInference.createFromOptions(context, options).also {
                    activeBackend = requestedBackend
                    Log.i(TAG, "LlmInference initialized with backend=$activeBackend")
                }
            } catch (gpuError: Exception) {
                Log.w(
                    TAG,
                    "Failed to initialize backend=$requestedBackend; falling back to CPU",
                    gpuError
                )
                val cpuOptions = LlmInference.LlmInferenceOptions.builder()
                    .setModelPath(modelFile.absolutePath)
                    .setPreferredBackend(LlmInference.Backend.CPU)
                    .build()
                LlmInference.createFromOptions(context, cpuOptions).also {
                    activeBackend = LlmInference.Backend.CPU
                    Log.i(TAG, "LlmInference initialized with backend=$activeBackend")
                }
            }
            Result.success(Unit)
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    override fun checkGrammar(text: String): Result<String> {
        if (text.isBlank()) {
            return Result.success(text)
        }
        val engine = llm ?: return Result.failure(IllegalStateException("Model not initialized"))
        return try {
            val prompt = buildPrompt(text)
            Log.i(TAG, "Running inference with backend=$activeBackend")
            val response = engine.generateResponse(prompt).replace('’', '\'').trim()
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
        llm?.close()
        llm = null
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

    private fun copyAssetToFile(assetName: String, target: File) {
        try {
            context.assets.open(assetName).use { input ->
                FileOutputStream(target).use { output ->
                    input.copyTo(output)
                }
            }
        } catch (e: IOException) {
            throw IOException(
                "Missing MediaPipe model asset $MODEL_FILENAME. " +
                    "Place the .task file in app/src/main/assets.",
                e
            )
        }
    }

    companion object {
        private const val TAG = "MediaPipeGrammarChecker"
        private const val MODEL_FILENAME = "Gemma3-1B-IT_multi-prefill-seq_q8_ekv1280.task"
    }
}
