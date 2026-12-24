// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import org.junit.Assert.assertEquals
import org.junit.Test

class PendingMessagesTest {
    private fun own(id: String, actionId: String?, status: String = "sent", text: String = "ok", ts: Long = 2_100) =
        Message(id = id, own = true, text = text, ts = ts, status = status, kind = "text", actionId = actionId)

    private fun send(id: String, at: Long = 2_000, state: String = PendingSend.SENDING) =
        PendingSend(actionId = id, chatId = "c", createdAt = at, text = "ok", state = state)

    private fun shown(messages: List<Message>, vararg pending: PendingSend) =
        PendingMessages.show(messages, pending.toList(), null).map { it.id to it.status }

    @Test
    fun theMessageWithItsActionIdTakesThePlaceOfThePendingOne() {
        val before = listOf(own("$1", null, ts = 1_000))
        assertEquals(listOf("$1" to "sent", "local:a" to "sending"), shown(before, send("a")))
        assertEquals(listOf("$1" to "sent", "$2" to "read"), shown(before + own("$2", "a", "read", "*other* text"), send("a")))
    }

    @Test
    fun aMessageThatOnlyLooksTheSameIsNeverTakenForIt() {
        for (state in listOf(PendingSend.SENDING, PendingSend.QUEUED, PendingSend.SENT, PendingSend.UNCONFIRMED)) {
            val pending = send("a", state = state)
            assertEquals(emptyMap<String, Message>(), PendingMessages.match(listOf(own("$1", null), own("$2", "b")), listOf(pending)))
            assertEquals(3, shown(listOf(own("$1", null), own("$2", "b")), pending).size)
        }
        val incoming = own("$1", "a").copy(own = false)
        assertEquals(2, shown(listOf(incoming), send("a")).size)
    }

    @Test
    fun equalTextsAreToldApart() {
        assertEquals(listOf("$2" to "sent", "local:a" to "sending"), shown(listOf(own("$2", "b")), send("a"), send("b", at = 2_050)))
    }

    @Test
    fun aMessageThatFailedOnThePhoneKeepsTheIdForRetry() {
        val queued = send("a", state = PendingSend.QUEUED)
        assertEquals(listOf("local:a" to "failed"), shown(listOf(own("$1", "a", "failed")), queued))
        assertEquals(listOf("local:a" to "unconfirmed"), shown(listOf(own("$1", "a", "unconfirmed")), queued))
        assertEquals(listOf("local:a" to "sending"), shown(listOf(own("$1", "a", "failed")), send("a")))
        assertEquals(listOf("local:a" to "waiting"), shown(listOf(own("$1", "a", "failed")), send("a", state = PendingSend.WAITING)))
    }

    @Test
    fun aReplyBelongsToTheNetworkOfItsMessage() {
        val reply = send("a").copy(replyTo = "$1", network = "whatsapp")
        val shown = PendingMessages.show(emptyList(), listOf(reply, send("b", at = 2_001)), "messenger")
        assertEquals(listOf("whatsapp", "messenger"), shown.map { it.network })
    }

    @Test
    fun itNamesTheMessageItAnswers() {
        val reply = send("a").copy(replyTo = "$7")
        assertEquals("$7", PendingMessages.show(emptyList(), listOf(reply), null).single().replyToId)
        // Also under its local id, once the phone shows it as failed.
        val failed = PendingMessages.show(listOf(own("$1", "a", "failed")), listOf(reply), null).single()
        assertEquals("local:a" to "$7", failed.id to failed.replyToId)
        // Never on the wire or the disk.
        assertEquals(false, "replyToId" in WireJson.encodeToString(Message.serializer(), failed))
    }

    @Test
    fun aChangedRouteDoesNotRenameWhatIsOnItsWay() {
        val noted = send("a").copy(route = "r1", network = "messenger")
        val unknown = send("b").copy(route = "r2")
        val current = send("c").copy(route = "r3")
        val shown = PendingMessages.show(emptyList(), listOf(noted, unknown, current), "whatsapp", "r3")
        assertEquals(listOf("messenger", null, "whatsapp"), shown.map { it.network })
    }

    @Test
    fun whatThePhoneCanNeverSendOffersNoRetry() {
        val refused = send("a", state = PendingSend.FAILED).copy(refused = true)
        val shown = PendingMessages.show(emptyList(), listOf(refused, send("b", state = PendingSend.FAILED)), null)
        assertEquals(listOf(false, true), shown.map { it.canRetry })
    }

    @Test
    fun aWaitingMessageStaysAtTheEnd() {
        assertEquals(
            listOf("$1" to "sent", "local:a" to "waiting"),
            shown(listOf(own("$1", null, ts = 3_000)), send("a", state = PendingSend.WAITING)),
        )
    }

    @Test
    fun aFailedSendStaysAtItsTime() {
        assertEquals(
            listOf("local:a" to "failed", "$1" to "sent"),
            shown(listOf(own("$1", null, ts = 3_000)), send("a", state = PendingSend.FAILED)),
        )
    }
}
