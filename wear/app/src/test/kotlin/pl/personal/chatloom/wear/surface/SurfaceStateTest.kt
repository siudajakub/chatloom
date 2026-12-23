// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import org.junit.Assert.assertEquals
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
    fun showsTheThreeNewestThatAreNotMuted() {
        val state = surfaceState(inbox, filledSecure = true, secure = true) as SurfaceState.Chats
        assertEquals(listOf("a", "b", "c"), state.chats.map { it.id })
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
    fun texts() {
        assertEquals("Anna · 2", Chat("a", "Anna", unread = 2).tileTitle())
        assertEquals("Anna · 99+", Chat("a", "Anna", unread = 120).tileTitle())
        assertEquals("Marek: line two", Chat("a", preview = "line\ntwo", previewSender = "Marek").tileDetail())
        assertEquals("3 new messages", Chat("a", unread = 3).tileDetail())
        assertEquals("😀", initialOf(" 😀 Family"))
        assertEquals("Ż", initialOf("żaneta"))
        assertEquals("?", initialOf("  "))
        assertEquals("99+", unreadLabel(100))
    }
}
