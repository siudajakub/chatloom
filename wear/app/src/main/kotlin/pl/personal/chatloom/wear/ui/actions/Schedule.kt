// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.actions

import java.time.LocalTime
import java.time.ZonedDateTime
import pl.personal.chatloom.wear.ui.Times

data class TimedChoice(val label: String, val at: Long?)

/** `at == null` mutes with no end. */
fun muteChoices(now: ZonedDateTime, times: Times): List<TimedChoice> = listOf(
    TimedChoice("For 1 hour", now.plusHours(1).millis()),
    TimedChoice("For 8 hours", now.plusHours(8).millis()),
    now.tomorrowAt(8).millis().let { TimedChoice("Until tomorrow ${times.time(it)}", it) },
    TimedChoice("Always", null),
)

/** Only moments still ahead; after 20:00 "tonight" is gone. */
fun reminderChoices(now: ZonedDateTime, times: Times): List<TimedChoice> = listOf(
    TimedChoice("In 1 hour", now.plusHours(1).millis()),
    now.todayAt(20).millis().let { TimedChoice("Tonight at ${times.time(it)}", it) },
    now.tomorrowAt(9).millis().let { TimedChoice("Tomorrow at ${times.time(it)}", it) },
).filter { it.at!! > now.millis() }

// Through the local date, so 8:00 stays 8:00 across a clock change.
private fun ZonedDateTime.todayAt(hour: Int) = toLocalDate().atTime(LocalTime.of(hour, 0)).atZone(zone)
private fun ZonedDateTime.tomorrowAt(hour: Int) = toLocalDate().plusDays(1).atTime(LocalTime.of(hour, 0)).atZone(zone)
private fun ZonedDateTime.millis() = toInstant().toEpochMilli()
