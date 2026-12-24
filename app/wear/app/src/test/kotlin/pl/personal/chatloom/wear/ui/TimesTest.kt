// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import java.time.LocalDateTime
import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Test

class TimesTest {
    private val zone = ZoneId.of("Europe/Warsaw")
    private val times = Times(zone, hours24 = true)
    private fun ms(text: String) = LocalDateTime.parse(text).atZone(zone).toInstant().toEpochMilli()
    private val now = ms("2026-12-23T17:10:00")

    @Test fun `ages are as short as they can be`() {
        val expected = mapOf(
            "2026-12-23T17:09:30" to "now", "2026-12-23T17:05:00" to "5m", "2026-12-23T14:00:00" to "3h", "2026-12-23T00:05:00" to "17h",
            "2026-12-22T16:00:00" to "Tue", "2026-12-17T10:00:00" to "Thu", "2026-12-16T10:00:00" to "16 Dec", "2025-11-02T10:00:00" to "Nov 25",
        )
        expected.forEach { (at, label) -> assertEquals(at, label, times.age(ms(at), now)) }
        assertEquals("", times.age(0, now))
        assertEquals("a phone clock ahead of the watch", "now", times.age(now + 90_000, now))
    }

    @Test fun `separators name the day only when it is not today`() {
        assertEquals("09:05", times.separator(ms("2026-12-23T09:05:00"), now))
        assertEquals("Yesterday 23:59", times.separator(ms("2026-12-22T23:59:00"), now))
        assertEquals("Sat 12:00", times.separator(ms("2026-12-19T12:00:00"), now))
        assertEquals("1 Dec, 12:00", times.separator(ms("2026-12-01T12:00:00"), now))
        assertEquals("31 Dec 2025, 12:00", times.separator(ms("2025-12-31T12:00:00"), now))
    }

    @Test fun `twelve hour clock`() {
        val twelve = Times(zone, hours24 = false)
        assertEquals("5:10 PM", twelve.time(now))
        assertEquals("5:10", twelve.face(now))
    }

    @Test fun durations() {
        assertEquals("0:14", Times.duration(14_000))
        assertEquals("5:00", Times.duration(300_000))
        assertEquals("0:00", Times.duration(-5))
    }
}
