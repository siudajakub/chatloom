// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient

// Names and meanings: wear/PROTOCOL.md. Enum-like fields stay strings on the
// wire and get safe defaults, so an older watch never fails on a newer phone.

@Serializable
data class Hello(
    val protocol: Int = 1,
    val account: String? = null,
    val accent: String = "#0A7CFF",
    val bubbleTop: String = "#1868C3",
    val bubbleBottom: String = "#0E5BB4",
    val quickReplies: List<String> = emptyList(),
    val reactions: List<String> = emptyList(),
    val hidden: Boolean = false,
    val unread: Int = 0,
    /** The phone can suggest replies; one that knows nothing of it does not say. */
    val suggestions: Boolean = false,
)

@Serializable
data class Inbox(
    /** Whose list this is; null when the phone does not say. */
    val account: String? = null,
    val hidden: Boolean = false,
    /** Only in the published list: nobody is signed in any more. */
    val signedOut: Boolean = false,
    /** False: names and text only inside the app, not on the tile. */
    val glance: Boolean = true,
    val unread: Int = 0,
    val updatedAt: Long = 0,
    val chats: List<Chat> = emptyList(),
    val hasMore: Boolean = false,
    /** Changes with everything the phone would report as an event; never kept on the disk. */
    val rev: String? = null,
    /** Only on the watch: how many rows the phone has named last. The rest is older and may be gone by now. */
    val confirmed: Int? = null,
)

@Serializable
data class Chat(
    val id: String,
    val title: String = "",
    val avatar: String? = null,
    val networks: List<String> = emptyList(),
    val group: Boolean = false,
    val preview: String = "",
    val previewSender: String? = null,
    val ts: Long = 0,
    val unread: Int = 0,
    val markedUnread: Boolean = false,
    val muted: Boolean = false,
    val pinned: Boolean = false,
    val canSend: Boolean = false,
    val sendVia: String? = null,
    /** The room a new message would go to now; only in merged chats. Opaque, and like [id] never logged. */
    val route: String? = null,
    val voice: String = "none",
    val ephemeral: Boolean = false,
    /** False only where replies must not be suggested, whatever [Hello.suggestions] says. */
    val suggest: Boolean = true,
    val link: String? = null,
) {
    val isUnread get() = unread > 0 || markedUnread

    /** The format for a recording that answers [message], or for a new one: `opus`, `aac` or `none`. */
    fun voiceFor(message: Message?): String = message?.voice?.takeIf { it in VOICE_FORMATS } ?: voice
}

private val VOICE_FORMATS = setOf("opus", "aac", "none")

@Serializable
data class Thread(
    val chat: Chat,
    val messages: List<Message> = emptyList(),
    val cursor: String? = null,
    val hasMore: Boolean = false,
    val reactions: List<String> = emptyList(),
    /** As [Inbox.rev], for this chat. */
    val rev: String? = null,
)

@Serializable
data class Message(
    val id: String,
    val sender: String = "",
    val own: Boolean = false,
    val ts: Long = 0,
    val kind: String = "other",
    val text: String = "",
    val truncated: Boolean = false,
    val edited: Boolean = false,
    val network: String? = null,
    val replyTo: Quote? = null,
    val reactions: List<Reaction> = emptyList(),
    /** On the watch also `waiting`: goes out by itself when the phone is back. */
    val status: String = "sent",
    val canReact: Boolean = false,
    val canReply: Boolean = false,
    val media: Media? = null,
    val transcript: Transcript? = null,
    val poll: Poll? = null,
    /** Only when this message's network records in another format than the chat: see [Chat.voiceFor]. */
    val voice: String? = null,
    /** Only on the watch: false on a `failed` message that the phone can never send. */
    val canRetry: Boolean = true,
    /** Only on the watch, for its own pending messages: the id of the message this one answers. */
    @Transient val replyToId: String? = null,
    /** Set on own messages that were sent from a watch. */
    val actionId: String? = null,
)

@Serializable data class Quote(val sender: String = "", val text: String = "")

@Serializable data class Reaction(val key: String, val count: Int = 1, val own: Boolean = false)

@Serializable
data class Media(
    val ref: String? = null,
    val w: Int = 0,
    val h: Int = 0,
    val durationMs: Long = 0,
    val playable: Boolean = false,
)

@Serializable
data class Transcript(
    val state: String = "none",
    val text: String? = null,
    val gist: String? = null,
    val canRequest: Boolean = false,
)

@Serializable
data class Poll(
    val question: String = "",
    val closed: Boolean = false,
    val multi: Boolean = false,
    val options: List<PollOption> = emptyList(),
)

@Serializable
data class PollOption(val id: String, val text: String = "", val votes: Int = 0, val own: Boolean = false)
