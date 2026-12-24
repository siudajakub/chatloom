// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Inbox

class SurfaceStateTest {
    private val inbox = Inbox(
        unread = 5,
        chats = listOf(
            Chat("p", "Pinned old", ts = 1, pinned = true),
            Chat("m", "Muted", ts = 9, muted = true),
            Chat("a", "A", ts = 8), Chat("b", "B", ts = 7), Chat("c", "C", ts = 6),
        ),
    )

    @Test
    fun showsTheTwoNewestThatAreNotMuted() {
        val state = surfaceState(inbox, filledSecure = true, secure = true) as SurfaceState.Chats
        assertEquals(listOf("a", "b"), state.chats.map { it.id })
        assertEquals(5, state.unread)
    }

    @Test
    fun hidesWithoutALockAndOnRequest() {
        assertEquals(SurfaceState.Hidden(5), surfaceState(inbox, filledSecure = true, secure = false))
        assertEquals(SurfaceState.Hidden(2), surfaceState(Inbox(hidden = true, unread = 2), true, true))
        assertEquals(SurfaceState.Empty, surfaceState(null, null, true))
        assertEquals(SurfaceState.Empty, surfaceState(Inbox(), true, true))
    }

    @Test
    fun withoutPreviewsOnlyTheCountIsShown() {
        assertEquals(SurfaceState.CountOnly(5), surfaceState(inbox.copy(glance = false), true, true))
        assertEquals(SurfaceState.CountOnly(0), surfaceState(Inbox(glance = false), null, false))
        assertEquals(SurfaceState.Hidden(5), surfaceState(inbox.copy(glance = false, hidden = true), true, true))
    }

    @Test
    fun onlyWhatIsDrawnCounts() {
        val before = drawn(inbox)
        // Muted, another order field, something only the app shows.
        val quiet = inbox.copy(updatedAt = 9, chats = inbox.chats.map { if (it.muted) it.copy(unread = 4, ts = 99) else it.copy(ts = it.ts + 10, canSend = true) })
        assertEquals(before, drawn(quiet))
        assertEquals(before.tile, drawn(inbox.copy(unread = 6)).tile)
        assertEquals("6", drawn(inbox.copy(unread = 6)).complication)
        assertNotEquals(before.tile, drawn(inbox.copy(chats = inbox.chats.map { it.copy(preview = "new") })).tile)
        assertNotEquals(before.tile, drawn(inbox.copy(hidden = true)).tile)
        assertNotEquals(before.tile, drawn(inbox.copy(glance = false)).tile)
        assertNotEquals(drawn(null).tile, drawn(Inbox(hidden = true)).tile)
        assertFalse("Pinned" in before.tile)
    }

    @Test
    fun texts() {
        // The name has its line to itself; the count is said once, as a number or in words.
        assertEquals("Anna", Chat("a", "Anna", unread = 2).tileTitle())
        assertEquals("Unknown", Chat("a", " ").tileTitle())
        assertEquals("99+", Chat("a", unread = 120, preview = "Hi").tileCount())
        assertNull(Chat("a", unread = 3).tileCount())
        assertNull(Chat("a", preview = "Hi").tileCount())
        assertEquals("Marek: line two", Chat("a", preview = "line\ntwo", previewSender = "Marek").tileDetail())
        assertEquals("3 new messages", Chat("a", unread = 3).tileDetail())
        assertEquals("😀", initialOf(" 😀 Family"))
        assertEquals("Ż", initialOf("żaneta"))
        assertEquals("?", initialOf("  "))
        assertEquals("99+", unreadLabel(100))
    }
}
