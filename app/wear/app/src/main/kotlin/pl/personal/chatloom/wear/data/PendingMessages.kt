// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

/**
 * Joins the watch's own unsettled sends with the phone's messages through the
 * action id, and through nothing else: a message that merely looks the same
 * must never make a pending one disappear. Both sides change in one step,
 * without a gap or a duplicate.
 */
internal object PendingMessages {
    /** actionId → the phone's message for it. */
    fun match(messages: List<Message>, pending: List<PendingSend>): Map<String, Message> {
        val ids = pending.mapTo(HashSet()) { it.actionId }
        val found = HashMap<String, Message>()
        messages.forEach { message ->
            val actionId = message.actionId
            if (message.own && actionId != null && actionId in ids) found[actionId] = message
        }
        return found
    }

    /** [network] and [route]: where a new message in this chat would go now. */
    fun show(messages: List<Message>, pending: List<PendingSend>, network: String?, route: String? = null): List<Message> {
        if (pending.isEmpty()) return messages
        val found = match(messages, pending)
        val retryable = pending.mapNotNull { send ->
            found[send.actionId]?.takeIf { it.status == "failed" || it.status == "unconfirmed" }?.let { it.id to send }
        }.toMap()
        // Under the local id, so that Retry reuses the first action id.
        val result = messages.mapTo(ArrayList(messages.size + pending.size)) { message ->
            retryable[message.id]?.let {
                message.copy(
                    id = it.localId,
                    status = if (it.state == PendingSend.SENDING || it.state == PendingSend.WAITING) it.state else message.status,
                    canRetry = !it.refused,
                    replyToId = it.replyTo,
                )
            } ?: message
        }
        pending.filter { it.actionId !in found }.sortedBy { it.createdAt }.forEach { send ->
            val local = local(send, network, route)
            val settledBadly = send.state == PendingSend.FAILED || send.state == PendingSend.UNCONFIRMED
            val next = if (settledBadly) result.indexOfFirst { it.ts > send.createdAt } else -1
            if (next >= 0) result.add(next, local) else result.add(local)
        }
        return result
    }

    private fun local(send: PendingSend, network: String?, route: String?) = Message(
        id = send.localId,
        sender = "You",
        own = true,
        ts = send.createdAt,
        kind = send.kind,
        text = if (send.kind == "voice") "Voice message" else send.text,
        // The chat may use another network by now: no name is better than a wrong one.
        network = send.network ?: network.takeIf { send.route == null || send.route == route },
        replyTo = send.quote,
        replyToId = send.replyTo,
        status = when (send.state) {
            PendingSend.SENDING, PendingSend.QUEUED -> "sending"
            else -> send.state
        },
        canRetry = !send.refused,
        media = if (send.kind == "voice") Media(durationMs = send.durationMs, playable = send.file != null) else null,
    )
}
