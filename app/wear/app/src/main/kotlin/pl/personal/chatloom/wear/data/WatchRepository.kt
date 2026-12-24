// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow

/** The only thing the UI, the tile and the complication know about the phone. */
interface WatchRepository {
    val link: StateFlow<Link>
    val hello: StateFlow<Hello>

    /** Last known list per filter: cached first, then fresh. */
    fun inbox(filter: InboxFilter): Flow<Loaded<Inbox>>
    suspend fun refreshInbox(filter: InboxFilter)

    /** Appends the next page to [inbox] while its [Inbox.hasMore] is true. */
    suspend fun loadMoreInbox(filter: InboxFilter): Outcome<Unit>
    suspend fun search(query: String): Outcome<Inbox>

    /** Cached messages first, then fresh, then live while collected. Includes local pending sends. */
    fun thread(chatId: String): Flow<Loaded<Thread>>
    suspend fun loadOlder(chatId: String): Outcome<Unit>

    /**
     * Ok once the message is stored and visible as pending in [thread]; the
     * phone's result arrives there too. Failed: nothing was stored or sent.
     *
     * [route] is the [Chat.route] the user saw; null takes the chat's present
     * one. It does not matter together with [replyTo].
     */
    suspend fun sendText(chatId: String, text: String, replyTo: String? = null, route: String? = null): Outcome<Unit>

    /** As [sendText]; after a failure the recording is still where it was. */
    suspend fun sendVoice(chatId: String, recording: Recording, replyTo: String? = null, route: String? = null): Outcome<Unit>

    /** Same action id as the first attempt. A `waiting` message needs none, but may be tried early. */
    fun retry(chatId: String, messageId: String)

    suspend fun react(chatId: String, messageId: String, key: String, remove: Boolean): Outcome<Unit>
    suspend fun vote(chatId: String, messageId: String, optionIds: List<String>): Outcome<Unit>
    suspend fun markRead(chatId: String, messageId: String?): Outcome<Unit>
    suspend fun markUnread(chatId: String): Outcome<Unit>
    suspend fun mute(chatId: String, muted: Boolean, until: Long? = null): Outcome<Unit>
    suspend fun pin(chatId: String, value: Boolean): Outcome<Unit>
    suspend fun archive(chatId: String, value: Boolean): Outcome<Unit>
    suspend fun remind(chatId: String, dueAt: Long): Outcome<Unit>
    suspend fun transcribe(chatId: String, messageId: String): Outcome<Transcript>

    /**
     * One to three replies for the user to choose from. Every call may cost
     * money, so none is ever repeated by itself. [avoid]: those already shown.
     */
    suspend fun suggest(chatId: String, replyTo: String? = null, avoid: List<String> = emptyList()): Outcome<List<String>>

    /** Encoded image bytes, from memory or disk cache when possible. */
    suspend fun image(ref: String, px: Int): ByteArray?
    suspend fun voiceAudio(chatId: String, messageId: String): Outcome<VoiceAudio>
    suspend fun openOnPhone(chatId: String?): Outcome<Unit>
}

enum class InboxFilter(val wire: String) { Main("main"), Unread("unread"), Aside("aside"), Requests("requests") }

enum class Link { Connecting, Connected, PhoneUnreachable, NoPhoneApp }

/** [stale]: from the cache, not confirmed by the phone since the app opened. */
data class Loaded<T>(val value: T?, val stale: Boolean = false, val error: Failure? = null)

/** Sound to play. Disappearing chats only ever give [InMemory]. */
sealed interface VoiceAudio {
    data class Stored(val file: File) : VoiceAudio
    class InMemory(val bytes: ByteArray) : VoiceAudio
}

data class Recording(val file: File, val durationMs: Long, val waveform: List<Int>)

sealed interface Outcome<out T> {
    data class Ok<T>(val value: T) : Outcome<T>
    data class Failed(val reason: Failure) : Outcome<Nothing>
}

enum class Failure(val wire: String) {
    PhoneUnreachable("phone_unreachable"), NoPhoneApp("no_phone_app"), Disabled("disabled"),
    SignedOut("signed_out"),
    NotReady("not_ready"), ContentHidden("content_hidden"), NotFound("not_found"),
    NotAllowed("not_allowed"), NeedsReview("needs_review"), Unsupported("unsupported"),
    TooLarge("too_large"), Timeout("timeout"), Internal("internal");

    companion object { fun of(wire: String?) = entries.firstOrNull { it.wire == wire } ?: Internal }
}
