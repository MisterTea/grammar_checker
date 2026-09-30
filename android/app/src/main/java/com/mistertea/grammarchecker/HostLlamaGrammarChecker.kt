package com.mistertea.grammarchecker

import android.util.Log
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject

/**
 * Gemma 4 E2B on the emulator's host, for emulators without AICore. Sends
 * the macOS app's exact request to its llama-server (or one started by
 * `android/scripts/start_host_llama.sh`), so results match macOS and iOS.
 * The style pass waits for [styleGate] so a test can observe the
 * corrections before style finishes.
 */
class HostLlamaGrammarChecker(
    private val baseUrl: String = DEFAULT_URL,
    private val styleGate: CountDownLatch = CountDownLatch(0)
) : GrammarCheckerEngine {
    override val name: String = "Host llama-server (Gemma 4 E2B)"

    @Volatile
    var styleFinished = false
        private set

    override fun initIfNeeded(): Result<Unit> = runCatching {
        request("GET", "/health", null)
        Unit
    }.recoverCatching { error ->
        throw IllegalStateException(
            "No llama-server at $baseUrl; open the macOS app or run android/scripts/start_host_llama.sh",
            error
        )
    }

    override fun checkGrammar(
        text: String,
        onCorrections: (SuggestionResult) -> Unit
    ): Result<SuggestionResult> = runCatching {
        val responses = mutableListOf<Pair<SuggestionPass, String>>()
        for (pass in SuggestionPass.entries) {
            if (pass == SuggestionPass.STYLE) {
                check(styleGate.await(5, TimeUnit.MINUTES)) { "Style pass was never released" }
            }
            responses += pass to generate(pass.system, pass.userPrompt(text))
            Log.i(TAG, "$pass response: ${responses.last().second}")
            if (pass == SuggestionPass.CORRECTIONS) {
                onCorrections(SuggestionResult(text, responses.toList()))
            }
        }
        styleFinished = true
        SuggestionResult(text, responses)
    }

    /** The macOS app's request (`LlamaServerRuntime.generate`). */
    private fun generate(system: String, user: String): String {
        val body = JSONObject()
            .put(
                "messages",
                JSONArray()
                    .put(JSONObject().put("role", "system").put("content", system))
                    .put(JSONObject().put("role", "user").put("content", user))
            )
            .put("temperature", 0)
            .put("max_tokens", 384)
            .put("chat_template_kwargs", JSONObject().put("enable_thinking", false))
            .put("response_format", JSONObject().put("type", "json_object"))
        val response = JSONObject(request("POST", "/v1/chat/completions", body))
        val content = response.getJSONArray("choices").getJSONObject(0)
            .getJSONObject("message").optString("content")
        check(content.isNotEmpty()) { "llama-server returned an empty response" }
        return content
    }

    private fun request(method: String, path: String, body: JSONObject?): String {
        val connection = URL(baseUrl + path).openConnection() as HttpURLConnection
        try {
            connection.requestMethod = method
            connection.connectTimeout = 5_000
            connection.readTimeout = 180_000
            if (body != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.outputStream.use { it.write(body.toString().toByteArray()) }
            }
            check(connection.responseCode == 200) { "llama-server returned ${connection.responseCode} for $path" }
            return connection.inputStream.bufferedReader().readText()
        } finally {
            connection.disconnect()
        }
    }

    override fun close() = Unit

    companion object {
        /** The macOS app's llama-server, as seen from the Android emulator. */
        const val DEFAULT_URL = "http://10.0.2.2:39281"
        private const val TAG = "HostLlamaGrammarChecker"
    }
}
