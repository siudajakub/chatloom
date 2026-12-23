// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream

/**
 * One byte (0 plain, 1 gzip), then UTF-8 JSON. The phone app has the same
 * object (android/…/wear/WearFrame.kt); PROTOCOL.md describes both.
 */
internal object Frame {
    const val MAX_BYTES = 95 * 1024
    private const val MAX_TEXT_BYTES = 2 * 1024 * 1024
    private const val GZIP_FROM = 512

    /** Null when the message does not fit even compressed. */
    fun wrap(json: String): ByteArray? {
        val text = json.toByteArray(Charsets.UTF_8)
        if (text.size > MAX_TEXT_BYTES) return null
        if (text.size >= GZIP_FROM) {
            val out = ByteArrayOutputStream(text.size / 2)
            out.write(1)
            GZIPOutputStream(out).use { it.write(text) }
            if (out.size() <= text.size) return out.toByteArray().takeIf { it.size <= MAX_BYTES }
        }
        return (byteArrayOf(0) + text).takeIf { it.size <= MAX_BYTES }
    }

    /** Null for anything malformed, too large or inflating past the limit. */
    fun unwrap(body: ByteArray): String? {
        if (body.isEmpty() || body.size > MAX_BYTES) return null
        val payload = ByteArrayInputStream(body, 1, body.size - 1)
        return try {
            when (body[0].toInt()) {
                0 -> payload.readBytes()
                1 -> GZIPInputStream(payload).use { limited(it, MAX_TEXT_BYTES) }
                else -> null
            }?.toString(Charsets.UTF_8)
        } catch (_: IOException) {
            null
        }
    }

    private fun limited(input: InputStream, max: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(8 * 1024)
        while (true) {
            val read = input.read(buffer)
            if (read < 0) return out.toByteArray()
            if (out.size() + read > max) return null
            out.write(buffer, 0, read)
        }
    }
}

/**
 * Files on a channel: an 8-byte length, then the bytes. The length is there
 * because a channel that breaks can look like a normal end of stream, and a
 * cut-off voice message must never be sent.
 */
internal object ChannelFile {
    const val MAX_BYTES = 12L * 1024 * 1024

    fun write(file: File, output: OutputStream) {
        val length = file.length()
        if (length !in 1..MAX_BYTES) throw IOException("Unsupported file size")
        val out = DataOutputStream(output.buffered(BUFFER))
        out.writeLong(length)
        file.inputStream().use { it.copyTo(out, BUFFER) }
        out.flush()
    }

    /** For content that must not touch the disk. Null when it is longer than [max]. */
    fun readBytes(input: InputStream, max: Int): ByteArray? {
        val data = DataInputStream(input.buffered(BUFFER))
        val length = data.readLong()
        if (length < 1) throw IOException("Unsupported file size")
        if (length > max) return null
        return ByteArray(length.toInt()).also { data.readFully(it) }
    }

    /** Leaves [target] complete or absent, never partial. */
    fun read(input: InputStream, target: File) {
        val data = DataInputStream(input.buffered(BUFFER))
        val length = data.readLong()
        if (length !in 1..MAX_BYTES) throw IOException("Unsupported file size")
        target.parentFile?.mkdirs()
        val part = File.createTempFile("part", ".tmp", target.parentFile)
        try {
            part.outputStream().use { out ->
                val buffer = ByteArray(BUFFER)
                var left = length
                while (left > 0) {
                    val read = data.read(buffer, 0, minOf(left, buffer.size.toLong()).toInt())
                    if (read < 0) throw EOFException("Channel ended early")
                    out.write(buffer, 0, read)
                    left -= read
                }
            }
            if (!part.renameTo(target)) throw IOException("Could not store the file")
        } finally {
            part.delete()
        }
    }

    private const val BUFFER = 16 * 1024
}
