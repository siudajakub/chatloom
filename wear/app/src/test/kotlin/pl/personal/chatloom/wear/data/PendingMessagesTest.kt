// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PendingMessagesTest {
    private fun own(id: String, text: String, ts: Long, status: String = "sent", kind: String = "text") =
        Message(id = id, own = true, text = text, ts = ts, status = status, kind = kind)

    private fun send(id: String, text: String, at: Long, state: String = PendingSend.SENDING, seen: List<String> = emptyList()) =
        PendingSend(actionId = id, chatId = "c", createdAt = at, text = text, state = state, seen = seen)

    private fun ids(messages: List<Message>, vararg pending: PendingSend) =
        PendingMessages.show(messages, pending.toList(), null).map { it.id }

    @Test
    fun theRealMessageTakesThePlaceOfThePendingOne() {
        val before = listOf(own("$1", "ok", 1_000))
        val pending = send("a", "ok", 2_000, seen = listOf("$1"))
        assertEquals(listOf("$1", "local:a"), ids(before, pending))
        assertEquals(listOf("$1", "$2"), ids(before + own("$2", "ok", 2_100), pending))
    }

    @Test
    fun equalTextsAreMatchedOnce() {
        val real = listOf(own("$2", "ok", 2_100))
        assertEquals(listOf("$2", "local:b"), ids(real, send("a", "ok", 2_000), send("b", "ok", 2_050)))
    }

    @Test
    fun anOldOrIncomingMessageIsNeverTakenForIt() {
        val old = listOf(own("$1", "ok", 1), Message(id = "$2", text = "ok", ts = 20_000_000))
        assertEquals(3, ids(old, send("a", "ok", 20_000_000)).size)
    }

    @Test
    fun aFailedSendIsNotReplacedByTheSameTextWrittenOnThePhone() {
        val shown = PendingMessages.show(
            listOf(own("$1", "ok", 3_000)), listOf(send("a", "ok", 2_000, PendingSend.FAILED)), null,
        )
        assertEquals(listOf("local:a", "$1"), shown.map { it.id })
        assertEquals("failed", shown.first().status)
    }

    @Test
    fun aMessageThatFailedOnThePhoneKeepsTheIdForRetry() {
        val shown = PendingMessages.show(
            listOf(own("$1", "ok", 2_100, status = "failed")), listOf(send("a", "ok", 2_000, PendingSend.QUEUED)), null,
        )
        assertEquals(listOf("local:a" to "failed"), shown.map { it.id to it.status })
    }

    @Test
    fun confirmedTextThatThePhoneShowsDifferentlyIsStillRecognised() {
        val real = listOf(own("$1", "bold", 2_100))
        assertEquals(listOf("$1"), ids(real, send("a", "**bold**", 2_000, PendingSend.SENT)))
        assertEquals(listOf("$1"), ids(real, send("a", "**bold**", 2_000, PendingSend.QUEUED)))
        assertEquals(listOf("$1", "local:a"), ids(real, send("a", "**bold**", 2_000)))
    }

    @Test
    fun voiceIsMatchedByKind() {
        val voice = send("a", "", 2_000).copy(kind = "voice")
        val messages = listOf(own("$1", "hi", 2_100), own("$2", "Voice message", 2_200, kind = "voice"))
        assertEquals(listOf("$1", "$2"), ids(messages, voice))
        assertTrue(PendingMessages.show(emptyList(), listOf(voice), null).single().kind == "voice")
    }
}
