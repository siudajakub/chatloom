// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import java.io.IOException
import java.security.MessageDigest
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import pl.personal.chatloom.wear.surface.Drawn

/** Every waiting or unsettled send. Kept apart from the cache: it is the user's own unsent text. */
@Serializable
internal data class PendingSend(
    val actionId: String,
    val chatId: String,
    val createdAt: Long,
    /** The phone's hash of the account it was written for; null while that is not known yet. */
    val account: String? = null,
    val kind: String = "text",
    val text: String = "",
    val replyTo: String? = null,
    val quote: Quote? = null,
    /** Where it goes, as far as known: of the message replied to, or of the [route]. */
    val network: String? = null,
    /** [Chat.route] as the user saw it, the same on every try. Null for a reply: its message decides. */
    val route: String? = null,
    val file: String? = null,
    val durationMs: Long = 0,
    val waveform: List<Int> = emptyList(),
    val state: String = SENDING,
    /** An earlier attempt may have arrived: a later "not reached" does not make it a definite failure. */
    val uncertain: Boolean = false,
    /** Written before the request goes out. A [SENDING] without it has certainly not left the watch. */
    val left: Boolean = false,
    /** The phone can never send this one. */
    val refused: Boolean = false,
    val settledAt: Long = 0,
    val ephemeral: Boolean = false,
) {
    val localId get() = LOCAL_PREFIX + actionId

    companion object {
        const val SENDING = "sending"

        /** Has certainly not left the watch; goes out by itself when the phone is back. */
        const val WAITING = "waiting"
        const val FAILED = "failed"
        const val UNCONFIRMED = "unconfirmed"

        /** The phone has stored it and is still sending. */
        const val QUEUED = "queued"

        /** Final; only waiting to see it in the thread. */
        const val SENT = "sent"
        const val LOCAL_PREFIX = "local:"
    }
}

/** The part of a list that may be on the disk; the tile and the complication draw only this. */
internal fun Inbox.stored(): Inbox {
    val page = chats.take(WatchStore.PAGE)
    return copy(
        hasMore = hasMore || chats.size > page.size,
        chats = page.filterNot { it.ephemeral },
        rev = null,
        confirmed = confirmed?.let { known -> page.take(known).count { !it.ephemeral } },
    )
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
    private val outbox = File(root, "outbox.json")
    private val voice = File(root, "voice")
    private val secureMark = File(root, "secure")
    private val reportedMark = File(root, "secure-reported")
    private val accountMark = File(root, "account")
    private val newestMark = File(root, "newest")
    private val drawnMark = File(content, "drawn")
    private val contentMark = File(content, "allowed")

    /** What the inbox files hold, as far as known. */
    private val inboxes = HashMap<InboxFilter, Inbox>()

    /** The size of all stored images; negative until it is counted. */
    private var imageTotal = -1L

    fun inbox(filter: InboxFilter): Inbox? = read(inboxFile(filter), Inbox.serializer()).also {
        if (it != null) inboxes[filter] = it else inboxes -= filter
    }

    /** Returns the list as stored. One that differs only in its time is not written again. */
    fun saveInbox(filter: InboxFilter, inbox: Inbox): Inbox {
        val stored = inbox.stored()
        if (inboxes[filter]?.copy(updatedAt = stored.updatedAt) != stored) {
            if (write(inboxFile(filter), Inbox.serializer(), stored)) inboxes[filter] = stored else inboxes -= filter
        }
        return stored
    }

    private fun inboxFile(filter: InboxFilter) = File(content, "inbox-${filter.wire}.json")

    fun hello(): Hello? = read(File(content, "hello.json"), Hello.serializer())
    fun saveHello(hello: Hello) = write(File(content, "hello.json"), Hello.serializer(), hello)

    fun thread(chatId: String): Thread? =
        read(File(threads, key(chatId)), Thread.serializer())?.takeIf { it.chat.id == chatId }

    fun saveThread(chatId: String, thread: Thread) {
        if (thread.chat.ephemeral) return dropThread(chatId)
        val last = thread.messages.takeLast(PAGE)
        val cut = last.size < thread.messages.size
        val file = File(threads, key(chatId))
        val new = !file.exists()
        write(
            file,
            Thread.serializer(),
            // The cursor belongs to the oldest loaded message; after a cut it
            // would skip the messages in between.
            thread.copy(messages = last, cursor = thread.cursor.takeUnless { cut }, hasMore = thread.hasMore || cut, rev = null),
        )
        // An unchanged thread is not written, but it was used.
        if (new) trim(threads, threadCount.toLong()) { 1 } else file.setLastModified(System.currentTimeMillis())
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
        val prefix = imagePrefix(ref)
        val file = images.listFiles { f -> f.name.startsWith(prefix) }?.minByOrNull { it.length() } ?: return null
        return try {
            file.readBytes()
        } catch (_: IOException) {
            null
        }
    }

    /** Whether [anyImage] would find one. */
    fun hasImage(ref: String): Boolean {
        val prefix = imagePrefix(ref)
        return images.list()?.any { it.startsWith(prefix) } == true
    }

    fun saveImage(ref: String, px: Int, bytes: ByteArray) {
        val file = File(images, imageName(ref, px))
        val before = file.length()
        if (!writeBytes(file, bytes)) return
        if (imageTotal < 0) imageTotal = images.listFiles().orEmpty().sumOf { it.length() }
        else imageTotal += bytes.size - before
        // Some room at once, so that a full cache is not sorted again for every new picture.
        if (imageTotal > imageBytes) imageTotal = trim(images, imageBytes / 10 * 9) { it.length() }
    }

    private fun imagePrefix(ref: String) = key(ref) + "-"
    private fun imageName(ref: String, px: Int) = "${imagePrefix(ref)}$px"

    fun mediaFile(chatId: String, messageId: String) = File(media, key("$chatId\n$messageId"))

    fun trimMedia() {
        trim(media, MEDIA_BYTES) { it.length() }
    }

    fun outbox(): List<PendingSend> = read(outbox, ListSerializer(PendingSend.serializer())).orEmpty()

    /** False when the disk refused it: the caller must not count on a restart. */
    fun saveOutbox(items: List<PendingSend>): Boolean {
        val lasting = items.filterNot { it.ephemeral }
        if (lasting.isEmpty()) return !outbox.exists() || outbox.delete()
        return write(outbox, ListSerializer(PendingSend.serializer()), lasting, durable = true)
    }

    fun voiceFile(actionId: String) = File(voice, actionId)

    /** Copies: until the send itself is stored, the recording belongs to the recorder. */
    fun keepVoice(actionId: String, recording: File): Boolean {
        val target = voiceFile(actionId)
        val kept = try {
            target.parentFile?.mkdirs()
            recording.inputStream().use { from -> target.outputStream().use { from.copyTo(it); it.fd.sync() } }
            target.length() > 0
        } catch (_: IOException) {
            false
        }
        if (!kept) target.delete()
        return kept
    }

    fun deleteVoiceExcept(actionIds: Set<String>) {
        voice.listFiles()?.filterNot { it.name in actionIds }?.forEach { it.delete() }
    }

    /** What the watch lock was when the cache was filled; null when unknown. */
    var filledSecure: Boolean?
        get() = mark(secureMark).toFlag()
        set(value) = setMark(secureMark, value?.let { if (it) "1" else "0" })

    /** The lock state the phone was last told; null when it was never told any. */
    var reportedSecure: Boolean?
        get() = mark(reportedMark).toFlag()
        set(value) = setMark(reportedMark, value?.let { if (it) "1" else "0" })

    /** The phone's hash of the account that everything here belongs to. */
    var account: String?
        get() = mark(accountMark)?.takeIf { it.isNotEmpty() }
        set(value) = setMark(accountMark, value)

    /** The phone's time of the newest list seen. Outlives every wipe, so that nothing older comes back after one. */
    var newest: Long
        get() = mark(newestMark)?.toLongOrNull() ?: 0
        set(value) = setMark(newestMark, value.toString())

    /** What the surfaces were last asked to draw. Goes with the content, so that a wipe is always drawn. */
    var drawn: Drawn?
        get() = mark(drawnMark)?.split('\n')?.takeIf { it.size == 2 }?.let { (tile, complication) -> Drawn(tile, complication) }
        set(value) = setMark(drawnMark, value?.let { "${it.tile}\n${it.complication}" })

    /** The phone has shown content to this watch in its present lock state. Goes with the content, too. */
    var contentAllowed: Boolean
        get() = mark(contentMark).toFlag() == true
        set(value) = setMark(contentMark, if (value) "1" else null)

    private fun mark(file: File): String? = try {
        file.readText()
    } catch (_: IOException) {
        null
    }

    private fun setMark(file: File, value: String?) {
        if (value == null) file.delete() else writeBytes(file, value.toByteArray())
    }

    private fun String?.toFlag(): Boolean? = when (this) { "1" -> true; "0" -> false; else -> null }

    fun wipeContent() {
        inboxes.clear()
        imageTotal = -1
        content.deleteRecursively()
    }

    /** The account last: a wipe cut short is then finished by the phone's next refusal. */
    fun wipeAccount() {
        wipeContent()
        outbox.delete()
        voice.deleteRecursively()
        account = null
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

    /**
     * Written beside and renamed, so a killed process leaves the old or the new
     * file. What is there already is only read: cheaper than wearing the flash.
     */
    private fun writeBytes(file: File, bytes: ByteArray, durable: Boolean = false): Boolean {
        if (holds(file, bytes)) return true
        val part = File(file.parentFile, file.name + ".tmp")
        return try {
            file.parentFile?.mkdirs()
            part.outputStream().use { it.write(bytes); if (durable) it.fd.sync() }
            part.renameTo(file).also { if (!it) part.delete() }
        } catch (_: IOException) {
            part.delete()
            false
        }
    }

    private fun holds(file: File, bytes: ByteArray): Boolean = try {
        file.length() == bytes.size.toLong() && file.readBytes().contentEquals(bytes)
    } catch (_: IOException) {
        false
    }

    /** Deletes what was unused the longest until the rest fits [budget]; returns the cost of that rest. */
    private fun trim(directory: File, budget: Long, cost: (File) -> Long): Long {
        var kept = 0L
        var full = false
        directory.listFiles().orEmpty().map { it to it.lastModified() }.sortedByDescending { it.second }
            .forEach { (file, _) ->
                val size = cost(file)
                full = full || kept + size > budget
                if (full) file.delete() else kept += size
            }
        return kept
    }

    private fun key(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        .take(16).joinToString("") { "%02x".format(it) }

    companion object {
        const val PAGE = 30
        private const val MEDIA_BYTES = 16L * 1024 * 1024
    }
}
