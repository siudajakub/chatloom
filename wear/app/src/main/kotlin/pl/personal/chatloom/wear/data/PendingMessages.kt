// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

/**
 * Joins the watch's own unsettled sends with the phone's messages. The phone
 * does not say which message a send became, so it is recognised by its text
 * and time; both sides change in one step, without a gap or a duplicate.
 */
internal object PendingMessages {
    private const val CLOCK_SKEW_MS = 10 * 60_000L
    private const val TEXT_LIMIT = 4000

    /** actionId → the phone's message for it. */
    fun match(messages: List<Message>, pending: List<PendingSend>): Map<String, Message> {
        if (pending.isEmpty()) return emptyMap()
        val free = messages.filterTo(ArrayList()) { it.own && it.kind != "deleted" }
        val found = HashMap<String, Message>()
        val ordered = pending.sortedBy { it.createdAt }
        fun take(send: PendingSend, same: (Message) -> Boolean) {
            val hit = free.firstOrNull { message ->
                message.kind == send.kind && message.id !in send.seen &&
                    message.ts >= send.createdAt - CLOCK_SKEW_MS &&
                    // After a definite failure an equal message was written by hand on the phone.
                    (send.state != PendingSend.FAILED || message.status == "failed") && same(message)
            } ?: return
            free.remove(hit)
            found[send.actionId] = hit
        }
        ordered.forEach { send ->
            take(send) { send.kind != "text" || it.text.comparable() == send.text.comparable() }
        }
        // The phone may show the text differently (formatting, a network prefix).
        val onPhone = setOf(PendingSend.SENT, PendingSend.QUEUED)
        ordered.filter { it.state in onPhone && it.actionId !in found }.forEach { send -> take(send) { true } }
        return found
    }

    fun show(messages: List<Message>, pending: List<PendingSend>, network: String?): List<Message> {
        if (pending.isEmpty()) return messages
        val found = match(messages, pending)
        val failedOnPhone = pending.mapNotNull { send ->
            found[send.actionId]?.takeIf { it.status == "failed" }?.let { it.id to send }
        }.toMap()
        // Under the local id, so that Retry reuses the first action id.
        val result = messages.mapTo(ArrayList(messages.size + pending.size)) { message ->
            failedOnPhone[message.id]?.let {
                message.copy(id = it.localId, status = if (it.state == PendingSend.SENDING) "sending" else "failed")
            } ?: message
        }
        pending.filter { it.actionId !in found }.sortedBy { it.createdAt }.forEach { send ->
            val local = local(send, network)
            val settledBadly = send.state == PendingSend.FAILED || send.state == PendingSend.UNCONFIRMED
            val next = if (settledBadly) result.indexOfFirst { it.ts > send.createdAt } else -1
            if (next >= 0) result.add(next, local) else result.add(local)
        }
        return result
    }

    private fun local(send: PendingSend, network: String?) = Message(
        id = send.localId,
        sender = "You",
        own = true,
        ts = send.createdAt,
        kind = send.kind,
        text = if (send.kind == "voice") "Voice message" else send.text,
        network = network,
        replyTo = send.quote,
        status = when (send.state) {
            PendingSend.SENDING, PendingSend.QUEUED -> "sending"
            else -> send.state
        },
        media = if (send.kind == "voice") Media(durationMs = send.durationMs, playable = send.file != null) else null,
    )

    private fun String.comparable() = take(TEXT_LIMIT).trim()
}
