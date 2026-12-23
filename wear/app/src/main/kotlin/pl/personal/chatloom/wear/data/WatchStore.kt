// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer

/** Every waiting or unsettled send. Kept apart from the cache: it is the user's own unsent text. */
@Serializable
internal data class PendingSend(
    val actionId: String,
    val chatId: String,
    val createdAt: Long,
    val kind: String = "text",
    val text: String = "",
    val replyTo: String? = null,
    val quote: Quote? = null,
    val file: String? = null,
    val durationMs: Long = 0,
    val waveform: List<Int> = emptyList(),
    val state: String = SENDING,
    /** An earlier attempt may have arrived: a later "not reached" does not make it a definite failure. */
    val uncertain: Boolean = false,
    /** The user's own messages that were already there, so an older one is never taken for this one. */
    val seen: List<String> = emptyList(),
    val settledAt: Long = 0,
    val ephemeral: Boolean = false,
) {
    val localId get() = LOCAL_PREFIX + actionId

    companion object {
        const val SENDING = "sending"
        const val FAILED = "failed"
        const val UNCONFIRMED = "unconfirmed"

        /** The phone has stored it and is still sending. */
        const val QUEUED = "queued"

        /** Final; only waiting to see it in the thread. */
        const val SENT = "sent"
        const val LOCAL_PREFIX = "local:"
    }
}

/**
 * App-private files. Calls are blocking and must come from one thread at a
 * time (the repository's single IO lane), so that a wipe cannot be overtaken
 * by an older write. Damaged files read as absent.
 */
internal class WatchStore(
    private val root: File,
    private val imageBytes: Long = 12L * 1024 * 1024,
    private val threadCount: Int = 20,
) {
    private val content = File(root, "content")
    private val threads = File(content, "threads")
    private val images = File(content, "images")
    private val media = File(content, "media")
    private val shortLived = File(root, "short-lived")
    private val outbox = File(root, "outbox.json")
    private val voice = File(root, "voice")
    private val secureMark = File(root, "secure")

    fun inbox(filter: InboxFilter): Inbox? = read(inboxFile(filter), Inbox.serializer())

    fun saveInbox(filter: InboxFilter, inbox: Inbox) = write(
        inboxFile(filter),
        Inbox.serializer(),
        inbox.copy(
            hasMore = inbox.hasMore || inbox.chats.size > PAGE,
            chats = inbox.chats.take(PAGE).filterNot { it.ephemeral },
        ),
    )

    private fun inboxFile(filter: InboxFilter) = File(content, "inbox-${filter.wire}.json")

    fun hello(): Hello? = read(File(content, "hello.json"), Hello.serializer())
    fun saveHello(hello: Hello) = write(File(content, "hello.json"), Hello.serializer(), hello)

    fun thread(chatId: String): Thread? =
        read(File(threads, key(chatId)), Thread.serializer())?.takeIf { it.chat.id == chatId }

    fun saveThread(chatId: String, thread: Thread) {
        if (thread.chat.ephemeral) return dropThread(chatId)
        val last = thread.messages.takeLast(PAGE)
        val cut = last.size < thread.messages.size
        write(
            File(threads, key(chatId)),
            Thread.serializer(),
            // The cursor belongs to the oldest loaded message; after a cut it
            // would skip the messages in between.
            thread.copy(messages = last, cursor = thread.cursor.takeUnless { cut }, hasMore = thread.hasMore || cut),
        )
        trim(threads, threadCount.toLong()) { 1 }
    }

    fun dropThread(chatId: String) {
        File(threads, key(chatId)).delete()
    }

    fun image(ref: String, px: Int): ByteArray? {
        val file = File(images, imageName(ref, px))
        val bytes = try {
            file.readBytes().takeIf { it.isNotEmpty() }
        } catch (_: IOException) {
            null
        }
        if (bytes != null) file.setLastModified(System.currentTimeMillis())
        return bytes
    }

    /** Any stored size of [ref]; for the tile, which must not ask the phone. */
    fun anyImage(ref: String): ByteArray? {
        val prefix = key(ref) + "-"
        val file = images.listFiles { f -> f.name.startsWith(prefix) }?.minByOrNull { it.length() } ?: return null
        return try {
            file.readBytes()
        } catch (_: IOException) {
            null
        }
    }

    fun saveImage(ref: String, px: Int, bytes: ByteArray) {
        writeBytes(File(images, imageName(ref, px)), bytes)
        trim(images, imageBytes) { it.length() }
    }

    private fun imageName(ref: String, px: Int) = "${key(ref)}-$px"

    fun mediaFile(chatId: String, messageId: String) = File(media, key("$chatId\n$messageId"))

    /** A player needs a file; for a disappearing chat it lives here for minutes and never past a restart. */
    fun shortLivedFile(chatId: String, messageId: String) = File(shortLived, key("$chatId\n$messageId"))

    fun wipeShortLived() {
        shortLived.deleteRecursively()
    }

    fun trimMedia() = trim(media, MEDIA_BYTES) { it.length() }

    fun outbox(): List<PendingSend> = read(outbox, ListSerializer(PendingSend.serializer())).orEmpty()

    /** False when the disk refused it: the caller must not count on a restart. */
    fun saveOutbox(items: List<PendingSend>): Boolean {
        val lasting = items.filterNot { it.ephemeral }
        if (lasting.isEmpty()) return !outbox.exists() || outbox.delete()
        return write(outbox, ListSerializer(PendingSend.serializer()), lasting, durable = true)
    }

    fun voiceFile(actionId: String) = File(voice, actionId)

    fun deleteVoiceExcept(actionIds: Set<String>) {
        voice.listFiles()?.filterNot { it.name in actionIds }?.forEach { it.delete() }
    }

    /** What the watch lock was when the cache was filled; null when unknown. */
    var filledSecure: Boolean?
        get() = try {
            when (secureMark.readText()) { "1" -> true; "0" -> false; else -> null }
        } catch (_: IOException) {
            null
        }
        set(value) {
            if (value == null) secureMark.delete() else writeBytes(secureMark, (if (value) "1" else "0").toByteArray())
        }

    fun wipeContent() {
        content.deleteRecursively()
        wipeShortLived()
    }

    private fun <T> read(file: File, serializer: KSerializer<T>): T? {
        if (!file.exists()) return null
        return try {
            WireJson.decodeFromString(serializer, file.readText())
        } catch (_: IOException) {
            null
        } catch (_: IllegalArgumentException) {
            file.delete()
            null
        }
    }

    private fun <T> write(file: File, serializer: KSerializer<T>, value: T, durable: Boolean = false): Boolean =
        writeBytes(file, WireJson.encodeToString(serializer, value).toByteArray(), durable)

    /** Written beside and renamed, so a killed process leaves the old or the new file. */
    private fun writeBytes(file: File, bytes: ByteArray, durable: Boolean = false): Boolean {
        val part = File(file.parentFile, file.name + ".tmp")
        return try {
            file.parentFile?.mkdirs()
            part.outputStream().use { it.write(bytes); if (durable) it.fd.sync() }
            part.renameTo(file)
        } catch (_: IOException) {
            part.delete()
            false
        }
    }

    private fun trim(directory: File, budget: Long, cost: (File) -> Long) {
        var left = budget
        directory.listFiles().orEmpty().map { it to it.lastModified() }.sortedByDescending { it.second }
            .forEach { (file, _) ->
                left -= cost(file)
                if (left < 0) file.delete()
            }
    }

    private fun key(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        .take(16).joinToString("") { "%02x".format(it) }

    companion object {
        const val PAGE = 30
        private const val MEDIA_BYTES = 16L * 1024 * 1024
    }
}
