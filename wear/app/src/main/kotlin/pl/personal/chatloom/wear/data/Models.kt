// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import kotlinx.serialization.Serializable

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
)

@Serializable
data class Inbox(
    /** Whose list this is; null when the phone does not say. */
    val account: String? = null,
    val hidden: Boolean = false,
    /** False: names and text only inside the app, not on the tile. */
    val glance: Boolean = true,
    val unread: Int = 0,
    val updatedAt: Long = 0,
    val chats: List<Chat> = emptyList(),
    val hasMore: Boolean = false,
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
    val voice: String = "none",
    val ephemeral: Boolean = false,
    val link: String? = null,
) {
    val isUnread get() = unread > 0 || markedUnread
}

@Serializable
data class Thread(
    val chat: Chat,
    val messages: List<Message> = emptyList(),
    val cursor: String? = null,
    val hasMore: Boolean = false,
    val reactions: List<String> = emptyList(),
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
    val status: String = "sent",
    val canReact: Boolean = false,
    val canReply: Boolean = false,
    val media: Media? = null,
    val transcript: Transcript? = null,
    val poll: Poll? = null,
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
