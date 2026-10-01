package com.mistertea.grammarchecker

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/** A model file pinned to one revision, checked by size and SHA-256. */
data class ModelFile(
    val url: String,
    val fileName: String,
    val sizeBytes: Long,
    val sha256: String
) {
    companion object {
        val gemma4E2B = ModelFile(
            url = "https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm/resolve/" +
                "b3ca0d2f076785a8f4b2219ddbd2bdb99954eae1/gemma-4-E2B-it.litertlm",
            fileName = "gemma-4-E2B-it.litertlm",
            sizeBytes = 2_588_147_712,
            sha256 = "181938105e0eefd105961417e8da75903eacda102c4fce9ce90f50b97139a63c"
        )
    }
}

/**
 * Downloads [model] into [directory], resuming an interrupted download.
 * A file only takes the final name once its checksum matches.
 */
class ModelDownloader(
    private val directory: File,
    private val model: ModelFile,
    private val freeSpace: () -> Long = { directory.usableSpace }
) {
    val file: File get() = File(directory, model.fileName)
    private val partial: File get() = File(directory, model.fileName + ".part")

    fun isDownloaded(): Boolean = file.length() == model.sizeBytes

    /** Returns the verified file; [onProgress] gets bytes so far and the total. */
    fun ensure(onProgress: (Long, Long) -> Unit = { _, _ -> }): File {
        if (isDownloaded()) return file
        directory.mkdirs()
        if (partial.length() > model.sizeBytes) partial.delete()
        val needed = model.sizeBytes - partial.length()
        if (freeSpace() < needed) {
            throw IOException(
                "Not enough storage: the model needs ${needed.inGigabytes()} GB free"
            )
        }
        fetchRemainder(onProgress)
        check(partial.length() == model.sizeBytes) { "The model download was incomplete" }
        if (sha256(partial) != model.sha256) {
            partial.delete()
            throw IOException("The downloaded model was corrupted; it will be downloaded again")
        }
        check(partial.renameTo(file)) { "Could not save the model" }
        return file
    }

    private fun fetchRemainder(onProgress: (Long, Long) -> Unit) {
        val offset = partial.length()
        val connection = URL(model.url).openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = 15_000
            connection.readTimeout = 60_000
            if (offset > 0) connection.setRequestProperty("Range", "bytes=$offset-")
            val append = when (connection.responseCode) {
                HttpURLConnection.HTTP_PARTIAL -> true
                HttpURLConnection.HTTP_OK -> false
                else -> throw IOException("Model download failed (HTTP ${connection.responseCode})")
            }
            var written = if (append) offset else 0L
            onProgress(written, model.sizeBytes)
            connection.inputStream.use { input ->
                FileOutputStream(partial, append).use { output ->
                    val buffer = ByteArray(1 shl 16)
                    var lastReported = written
                    while (true) {
                        val count = input.read(buffer)
                        if (count < 0) break
                        output.write(buffer, 0, count)
                        written += count
                        if (written - lastReported >= REPORT_EVERY) {
                            onProgress(written, model.sizeBytes)
                            lastReported = written
                        }
                    }
                }
            }
            onProgress(written, model.sizeBytes)
        } finally {
            connection.disconnect()
        }
    }

    companion object {
        private const val REPORT_EVERY = 8L shl 20

        fun sha256(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input ->
                val buffer = ByteArray(1 shl 20)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }

        private fun Long.inGigabytes(): String = "%.1f".format(this / 1e9)
    }
}
