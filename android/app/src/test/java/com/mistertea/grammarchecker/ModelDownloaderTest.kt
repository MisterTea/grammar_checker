package com.mistertea.grammarchecker

import com.sun.net.httpserver.HttpServer
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.nio.file.Files
import java.security.MessageDigest
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class ModelDownloaderTest {
    private val body = ByteArray(300_000) { (it % 251).toByte() }
    private lateinit var server: HttpServer
    private lateinit var directory: File
    private val ranges = mutableListOf<String?>()
    private var honorRange = true

    @Before
    fun setUp() {
        directory = Files.createTempDirectory("models").toFile()
        server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/model") { exchange ->
            val range = exchange.requestHeaders.getFirst("Range")
            ranges += range
            val start = range?.takeIf { honorRange }?.removePrefix("bytes=")?.removeSuffix("-")?.toInt()
            val slice = body.copyOfRange(start ?: 0, body.size)
            exchange.sendResponseHeaders(if (start != null) 206 else 200, slice.size.toLong())
            exchange.responseBody.use { it.write(slice) }
        }
        server.start()
    }

    @After
    fun tearDown() {
        server.stop(0)
        directory.deleteRecursively()
    }

    private fun model(sha256: String = sha(body)) = ModelFile(
        url = "http://127.0.0.1:${server.address.port}/model",
        fileName = "model.litertlm",
        sizeBytes = body.size.toLong(),
        sha256 = sha256
    )

    private fun sha(bytes: ByteArray) =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    @Test
    fun downloadsVerifiesAndReportsProgress() {
        val progress = mutableListOf<Long>()
        val file = ModelDownloader(directory, model()).ensure { done, total ->
            assertEquals(body.size.toLong(), total)
            progress += done
        }
        assertArrayEquals(body, file.readBytes())
        assertEquals(body.size.toLong(), progress.last())
        assertFalse(File(directory, "model.litertlm.part").exists())
    }

    @Test
    fun resumesAPartialDownload() {
        File(directory, "model.litertlm.part").writeBytes(body.copyOfRange(0, 100_000))
        val file = ModelDownloader(directory, model()).ensure()
        assertEquals(listOf<String?>("bytes=100000-"), ranges)
        assertArrayEquals(body, file.readBytes())
    }

    @Test
    fun restartsWhenTheServerIgnoresTheRange() {
        honorRange = false
        File(directory, "model.litertlm.part").writeBytes(ByteArray(100_000))
        assertArrayEquals(body, ModelDownloader(directory, model()).ensure().readBytes())
    }

    @Test
    fun aDownloadedModelIsNotFetchedAgain() {
        val downloader = ModelDownloader(directory, model())
        downloader.ensure()
        downloader.ensure()
        assertEquals(1, ranges.size)
        assertTrue(downloader.isDownloaded())
    }

    @Test
    fun aCorruptDownloadIsDiscarded() {
        val downloader = ModelDownloader(directory, model(sha256 = "0".repeat(64)))
        try {
            downloader.ensure()
            fail("expected a checksum failure")
        } catch (error: IOException) {
            assertTrue(error.message!!.contains("corrupted"))
        }
        assertFalse(downloader.file.exists())
        assertFalse(File(directory, "model.litertlm.part").exists())
    }

    @Test
    fun refusesWithoutEnoughStorage() {
        val downloader = ModelDownloader(directory, model(), freeSpace = { 1_000 })
        try {
            downloader.ensure()
            fail("expected a storage failure")
        } catch (error: IOException) {
            assertTrue(error.message!!.startsWith("Not enough storage"))
        }
        assertTrue(ranges.isEmpty())
    }
}
