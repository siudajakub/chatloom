// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Quote
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.ui.chat.TimelineRow
import pl.personal.chatloom.wear.ui.chat.isEmojiOnly
import pl.personal.chatloom.wear.ui.chat.newestDelivered
import pl.personal.chatloom.wear.ui.chat.timeline
import pl.personal.chatloom.wear.ui.chat.unsent

class TimelineTest {
    private val times = Times(ZoneId.of("UTC"), hours24 = true)
    private val start = 1_798_000_000_000L
    private fun message(id: String, sender: String, minute: Int, network: String? = null) =
        Message(id, sender, sender == "You", start + minute * 60_000L, "text", id, network = network)

    private fun rows(thread: Thread) = timeline(thread, times).asReversed()
    private fun entry(thread: Thread, id: String) = rows(thread).filterIsInstance<TimelineRow.Entry>().first { it.message.id == id }

    @Test fun `messages close together join, others do not`() {
        val thread = Thread(Chat("c"), listOf(message("a", "Ana", 0), message("b", "Ana", 2), message("c", "Ana", 9), message("d", "You", 10)))
        assertTrue(entry(thread, "a").joinsBelow)
        assertTrue(entry(thread, "b").joinsAbove)
        assertFalse(entry(thread, "b").joinsBelow)
        assertFalse(entry(thread, "d").joinsAbove)
    }

    @Test fun `a reply starts a new group`() {
        val thread = Thread(Chat("c"), listOf(message("a", "Ana", 0), message("b", "Ana", 1).copy(replyTo = Quote("You", "hi"))))
        assertFalse(entry(thread, "b").joinsAbove)
    }

    @Test fun `names only in groups and once per series`() {
        val messages = listOf(message("a", "Ana", 0), message("b", "Ana", 1), message("c", "You", 2))
        val group = Thread(Chat("c", group = true), messages)
        assertEquals("Ana", entry(group, "a").sender)
        assertNull(entry(group, "b").sender)
        assertNull(entry(group, "c").sender)
        assertNull(entry(Thread(Chat("c"), messages), "a").sender)
    }

    @Test fun `a merged chat names the network where it changes`() {
        val chat = Chat("c", networks = listOf("whatsapp", "messenger"))
        val thread = Thread(chat, listOf(message("a", "Ana", 0, "whatsapp"), message("b", "Ana", 1, "whatsapp"), message("c", "Ana", 2, "messenger")))
        assertEquals("whatsapp", entry(thread, "a").network)
        assertNull(entry(thread, "b").network)
        assertEquals("messenger", entry(thread, "c").network)
        assertFalse(entry(thread, "c").joinsAbove)
    }

    @Test fun `time appears after an hour and never above a page still loading`() {
        val thread = Thread(Chat("c"), listOf(message("a", "Ana", 0), message("b", "Ana", 59), message("c", "Ana", 119)))
        assertEquals(listOf("t:a", "t:c"), rows(thread).filterIsInstance<TimelineRow.Separator>().map { it.key })
        assertEquals(listOf("t:c"), rows(thread.copy(hasMore = true)).filterIsInstance<TimelineRow.Separator>().map { it.key })
    }

    @Test fun `status stays with the last own message and with trouble`() {
        val thread = Thread(Chat("c"), listOf(message("a", "You", 0).copy(status = "failed"), message("b", "You", 1).copy(status = "read"), message("c", "You", 2).copy(status = "read")))
        assertTrue(entry(thread, "a").showStatus)
        assertFalse(entry(thread, "b").showStatus)
        assertTrue(entry(thread, "c").showStatus)
    }

    @Test fun `a pending send is never the message marked as read`() {
        val thread = Thread(Chat("c"), listOf(message("a", "Ana", 0), message("local", "You", 1).copy(status = "sending")))
        assertEquals("a", thread.newestDelivered()?.id)
    }

    @Test fun `only messages the phone has can be answered`() {
        val own = message("a", "You", 0)
        listOf("sending", "failed", "unconfirmed").forEach { assertTrue(it, own.copy(status = it).unsent) }
        listOf("sent", "read").forEach { assertFalse(it, own.copy(status = it).unsent) }
        assertFalse(message("b", "Ana", 0).copy(status = "failed").unsent)
    }

    @Test fun `large emoji`() {
        listOf("😂", "😂😂", "❤️", "👩‍👩‍👧", "🇵🇱", "👍🏽").forEach { assertTrue(it, it.isEmojiOnly()) }
        listOf("", "ok 👍", "😂😂😂😂", "12", "a").forEach { assertFalse(it, it.isEmojiOnly()) }
    }
}
