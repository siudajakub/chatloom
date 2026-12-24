// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.compose.runtime.Immutable
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Poll
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.voice.VoiceFormat

/** One row of the conversation. Keys stay the same when older messages arrive. */
sealed interface TimelineRow {
    val key: String

    /** The words depend on today, so the row only knows the moment. */
    data class Separator(override val key: String, val ts: Long) : TimelineRow

    // Messages are only ever replaced, so an equal row need not be composed again.
    @Immutable
    data class Entry(
        val message: Message,
        val joinsAbove: Boolean,
        val joinsBelow: Boolean,
        val sender: String?,
        val network: String?,
        val showStatus: Boolean,
    ) : TimelineRow {
        override val key get() = "m:${message.id}"
    }
}

private const val GroupGapMs = 5 * 60_000L
private const val SeparatorGapMs = 60 * 60_000L

private val Unbubbled = setOf("call", "notice")

/** Messenger-like grouping, newest row first (the list is laid out from the bottom). */
fun timeline(thread: Thread, times: Times): List<TimelineRow> {
    // Two rows with one key would crash the list; the later copy is the newer one.
    val messages = thread.messages.asReversed().distinctBy { it.id }.asReversed()
    val merged = thread.chat.networks.size > 1
    // Only the last delivered own message says "Read" or "Sent", as in Messenger.
    val lastOwn = messages.lastOrNull()?.takeIf { it.own }?.id

    fun separated(index: Int): Boolean {
        if (index == 0) return !thread.hasMore
        val before = messages[index - 1]
        return messages[index].ts - before.ts >= SeparatorGapMs || !times.sameDay(before.ts, messages[index].ts)
    }

    fun joined(index: Int): Boolean {
        if (index <= 0 || index >= messages.size) return false
        val a = messages[index - 1]
        val b = messages[index]
        return !separated(index) && a.own == b.own && a.sender == b.sender && a.network == b.network &&
            b.ts - a.ts < GroupGapMs && b.replyTo == null && a.kind !in Unbubbled && b.kind !in Unbubbled
    }

    /** Several messages waiting in a row say so once, under the last. */
    fun sameWait(index: Int) = messages[index].status == "waiting" && messages.getOrNull(index + 1)?.let { it.own && it.status == "waiting" } == true

    val rows = ArrayList<TimelineRow>(messages.size + 8)
    messages.forEachIndexed { index, message ->
        if (separated(index)) rows += TimelineRow.Separator("t:${message.id}", message.ts)
        val joinsAbove = joined(index)
        rows += TimelineRow.Entry(
            message = message,
            joinsAbove = joinsAbove,
            joinsBelow = joined(index + 1),
            sender = message.sender.takeIf { thread.chat.group && !message.own && !joinsAbove && message.kind !in Unbubbled },
            network = message.network.takeIf { merged && (index == 0 || messages[index - 1].network != it) },
            showStatus = message.own && (message.id == lastOwn || message.status !in setOf("sent", "read")) && !sameWait(index),
        )
    }
    return rows.asReversed()
}

/** The labels the phone uses when a photo, video or sticker has no caption of its own. */
private val PlainLabels = setOf("photo", "image", "picture", "gif", "video", "video message", "sticker", "voice message", "file", "location")

fun Message.caption(): String? = text.takeIf { it.isNotBlank() && it.trim().lowercase() !in PlainLabels }

/** What a quote or a screen title calls the message. */
fun Message.summary(): String = when {
    poll != null -> poll.question
    kind == "voice" -> transcript?.gist ?: transcript?.text ?: "Voice message"
    else -> text.ifBlank { "Message" }
}

/** Newest message the phone knows; a local pending send has no id there yet. */
fun Thread.newestDelivered(): Message? = messages.lastOrNull { !it.own || it.status == "sent" || it.status == "read" }

/** The id of the last message on the screen, the user's own unsent ones included. */
val Loaded<Thread>.newest: String? get() = value?.messages?.lastOrNull()?.id

/** Not with the phone yet: it can neither be answered nor reacted to there. */
val Message.unsent get() = own && status in setOf("sending", "waiting", "failed", "unconfirmed")

/** On its way, now or as soon as the phone is back: nothing for the user to do. */
val Message.pending get() = own && (status == "sending" || status == "waiting")

/** The choices of a poll, each once: the phone's list may repeat an id. */
val Poll.choices get() = options.distinctBy { it.id }

fun Loaded<Thread>.message(id: String?): Message? = if (id == null) null else value?.messages?.lastOrNull { it.id == id }

/**
 * Where an answer goes: [quote] is null for a new message, [network] is named
 * only if there are several to choose from, [voice] is null where no recording
 * is taken. [route] belongs to [network]: what the user reads is where it goes.
 */
@Immutable
data class Target(val quote: String?, val network: String?, val route: String?, val voice: VoiceFormat?)

/**
 * A reply goes where its message came from, whatever the chat would choose for
 * a new one. [original] is null while it is not loaded: then its network and
 * format are not known, and the chat's own could be wrong.
 */
fun Chat.target(replyTo: String?, original: Message?): Target {
    val merged = networks.size > 1
    if (replyTo == null) return Target(null, sendVia.takeIf { merged }, route, VoiceFormat.of(voice))
    if (original == null) return Target("An earlier message", null, null, if (merged) null else VoiceFormat.of(voice))
    val quote = "${if (original.own) "You" else original.sender}: ${original.summary()}"
    return Target(quote, original.network.takeIf { merged }, null, VoiceFormat.of(voiceFor(original)))
}
