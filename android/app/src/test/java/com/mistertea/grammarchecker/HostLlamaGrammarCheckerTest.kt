package com.mistertea.grammarchecker

import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class HostLlamaGrammarCheckerTest {
    private lateinit var server: HttpServer
    private val requests: MutableList<JSONObject> = Collections.synchronizedList(mutableListOf())
    @Volatile private var healthStatus = 200
    @Volatile private var completionStatus = 200
    @Volatile private var content: (system: String, user: String) -> String = { system, user ->
        val text = user.removePrefix("Analyze this text:\n")
        when (system) {
            SuggestionPass.SPELLING.system -> editsJson(text, EditSpec("recieve", "receive", "spelling"))
            SuggestionPass.STYLE.system -> editsJson(text, EditSpec("gonna", "going to", "style"))
            else -> """{"edits":[]}"""
        }
    }

    private val baseUrl get() = "http://127.0.0.1:${server.address.port}"

    @Before
    fun startServer() {
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/health") { exchange ->
            exchange.sendResponseHeaders(healthStatus, -1)
            exchange.close()
        }
        server.createContext("/v1/chat/completions") { exchange ->
            val body = JSONObject(exchange.requestBody.bufferedReader().readText())
            requests += body
            val messages = body.getJSONArray("messages")
            val reply = JSONObject().put(
                "choices",
                JSONArray().put(
                    JSONObject().put(
                        "message",
                        JSONObject().put(
                            "content",
                            content(
                                messages.getJSONObject(0).getString("content"),
                                messages.getJSONObject(1).getString("content")
                            )
                        )
                    )
                )
            ).toString().toByteArray()
            exchange.sendResponseHeaders(completionStatus, reply.size.toLong())
            exchange.responseBody.use { it.write(reply) }
        }
        server.start()
    }

    @After
    fun stopServer() = server.stop(0)

    @Test
    fun initSucceedsWhenTheServerIsHealthy() {
        assertTrue(HostLlamaGrammarChecker(baseUrl).initIfNeeded().isSuccess)
    }

    @Test
    fun initExplainsHowToStartTheServer() {
        healthStatus = 503
        val error = HostLlamaGrammarChecker(baseUrl).initIfNeeded().exceptionOrNull()!!
        assertTrue(error.message!!.contains("start_host_llama.sh"))
        assertTrue(error.cause!!.message!!.contains("503"))
    }

    @Test
    fun initFailsWithoutAServer() {
        val url = baseUrl
        server.stop(0)
        assertTrue(HostLlamaGrammarChecker(url).initIfNeeded().isFailure)
    }

    @Test
    fun sendsTheMacOSRequestForEachPass() {
        val checker = HostLlamaGrammarChecker(baseUrl)
        val text = "I'm gonna recieve it."
        val result = checker.checkGrammar(text) {}.getOrThrow()

        assertEquals("I'm going to receive it.", result.revised)
        assertEquals(SuggestionPass.entries.size, requests.size)
        for ((request, pass) in requests.zip(SuggestionPass.entries)) {
            val messages = request.getJSONArray("messages")
            assertEquals("system", messages.getJSONObject(0).getString("role"))
            assertEquals(pass.system, messages.getJSONObject(0).getString("content"))
            assertEquals(pass.userPrompt(text), messages.getJSONObject(1).getString("content"))
            assertEquals(0, request.getInt("temperature"))
            assertEquals(384, request.getInt("max_tokens"))
            assertFalse(request.getJSONObject("chat_template_kwargs").getBoolean("enable_thinking"))
            assertEquals("json_object", request.getJSONObject("response_format").getString("type"))
        }
        assertTrue(checker.styleFinished)
    }

    @Test
    fun reportsCorrectionsBeforeTheGatedStylePass() {
        val gate = CountDownLatch(1)
        val checker = HostLlamaGrammarChecker(baseUrl, styleGate = gate)
        val corrections = CountDownLatch(1)
        var early: String? = null
        var result: Result<SuggestionResult>? = null
        val worker = thread {
            result = checker.checkGrammar("I'm gonna recieve it.") {
                early = it.revised
                corrections.countDown()
            }
        }

        assertTrue(corrections.await(10, TimeUnit.SECONDS))
        assertEquals("I'm gonna receive it.", early)
        assertFalse(checker.styleFinished)
        assertEquals(SuggestionPass.entries.size - 1, requests.size)

        gate.countDown()
        worker.join(10_000)
        assertEquals("I'm going to receive it.", result!!.getOrThrow().revised)
        assertTrue(checker.styleFinished)
    }

    @Test
    fun emptyResponsesFail() {
        content = { _, _ -> "" }
        val error = HostLlamaGrammarChecker(baseUrl).checkGrammar("Hi.") {}.exceptionOrNull()!!
        assertEquals("llama-server returned an empty response", error.message)
    }

    @Test
    fun serverErrorsFail() {
        completionStatus = 500
        val error = HostLlamaGrammarChecker(baseUrl).checkGrammar("Hi.") {}.exceptionOrNull()!!
        assertTrue(error.message!!.contains("500"))
    }

    @Test
    fun closeIsHarmless() {
        HostLlamaGrammarChecker(baseUrl).close()
    }
}
