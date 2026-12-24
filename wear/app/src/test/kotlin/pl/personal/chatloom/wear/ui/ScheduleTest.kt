// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import pl.personal.chatloom.wear.ui.actions.muteChoices
import pl.personal.chatloom.wear.ui.actions.reminderChoices

class ScheduleTest {
    private val warsaw = ZoneId.of("Europe/Warsaw")
    private val times = Times(warsaw, hours24 = true)
    private fun muteChoices(now: ZonedDateTime) = muteChoices(now, times)
    private fun reminderChoices(now: ZonedDateTime) = reminderChoices(now, times)
    private fun at(text: String, zone: ZoneId = warsaw) = ZonedDateTime.of(java.time.LocalDateTime.parse(text), zone)
    private fun utc(ms: Long?) = Instant.ofEpochMilli(ms!!).toString()

    @Test fun `mute ends after hours, tomorrow morning or never`() {
        val choices = muteChoices(at("2026-12-23T17:10:00")).map { it.at }
        assertEquals(listOf("2026-12-23T17:10:00Z", "2026-12-24T00:10:00Z", "2026-12-24T07:00:00Z"), choices.take(3).map(::utc))
        assertNull(choices[3])
    }

    @Test fun `evening reminder disappears once it has passed`() {
        assertEquals(listOf("In 1 hour", "Tonight at 20:00", "Tomorrow at 09:00"), reminderChoices(at("2026-12-23T19:59:59")).map { it.label })
        assertEquals(listOf("In 1 hour", "Tomorrow at 09:00"), reminderChoices(at("2026-12-23T20:00:00")).map { it.label })
        assertEquals(listOf("In 1 hour", "Tomorrow at 09:00"), reminderChoices(at("2026-12-23T23:30:00")).map { it.label })
    }

    @Test fun `labels follow the watch's own 12 or 24 hours`() {
        val now = at("2026-12-23T17:10:00")
        assertEquals("Until tomorrow 08:00", muteChoices(now)[2].label)
        val twelve = Times(warsaw, hours24 = false)
        assertEquals("Until tomorrow 8:00 AM", muteChoices(now, twelve)[2].label)
        assertEquals(listOf("In 1 hour", "Tonight at 8:00 PM", "Tomorrow at 9:00 AM"), reminderChoices(now, twelve).map { it.label })
    }

    @Test fun `eight in the morning stays eight across both clock changes`() {
        // Clocks go forward in the night to 28 March 2027 and back in the night to 31 October 2027.
        assertEquals("2027-03-28T06:00:00Z", utc(muteChoices(at("2027-03-27T22:00:00"))[2].at))
        assertEquals("2027-10-31T07:00:00Z", utc(muteChoices(at("2027-10-30T22:00:00"))[2].at))
        assertEquals("2027-03-28T07:00:00Z", utc(reminderChoices(at("2027-03-27T21:00:00")).last().at))
    }

    @Test fun `hours are real hours when the clock changes`() {
        val before = at("2027-03-28T01:30:00")
        assertEquals(before.toInstant().plusSeconds(3600), Instant.ofEpochMilli(muteChoices(before)[0].at!!))
    }

    @Test fun `the watch's own zone decides`() {
        assertEquals("2026-12-24T14:00:00Z", utc(reminderChoices(at("2026-12-23T21:00:00", ZoneId.of("America/New_York"))).last().at))
    }
}
