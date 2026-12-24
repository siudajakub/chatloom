// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.temporal.ChronoUnit
import java.util.Locale

/** All date and time wording, in English like the rest of the app. */
class Times(private val zone: ZoneId, hours24: Boolean) {
    private val clock = format(if (hours24) "HH:mm" else "h:mm a")

    private val face = format(if (hours24) "HH:mm" else "h:mm")

    fun time(ts: Long): String = clock.format(at(ts))

    /** For the clock at the top, which never says AM or PM on a watch. */
    fun face(ts: Long): String = face.format(at(ts))

    /** As short as possible for a list row: "now", "5m", "3h", "Mon", "12 Dec". */
    fun age(ts: Long, now: Long): String {
        if (ts <= 0) return ""
        val minutes = Duration.ofMillis(now - ts).toMinutes()
        val days = daysBetween(ts, now)
        return when {
            minutes < 1 -> "now"
            minutes < 60 -> "${minutes}m"
            days == 0L || minutes < 12 * 60 -> "${minutes / 60}h"
            days < 7 -> Weekday.format(at(ts))
            at(ts).year == at(now).year -> DayMonth.format(at(ts))
            else -> MonthYear.format(at(ts))
        }
    }

    /** The same moment for TalkBack, which reads "3h" badly. */
    fun spokenAge(ts: Long, now: Long): String = if (ts <= 0) "" else separator(ts, now)

    /** Above a new part of the conversation. */
    fun separator(ts: Long, now: Long): String {
        val days = daysBetween(ts, now)
        return when {
            days <= 0L -> time(ts)
            days == 1L -> "Yesterday ${time(ts)}"
            days < 7 -> "${Weekday.format(at(ts))} ${time(ts)}"
            at(ts).year == at(now).year -> "${DayMonth.format(at(ts))}, ${time(ts)}"
            else -> "${DayMonthYear.format(at(ts))}, ${time(ts)}"
        }
    }

    fun sameDay(a: Long, b: Long): Boolean = date(a) == date(b)

    private fun daysBetween(ts: Long, now: Long) = ChronoUnit.DAYS.between(date(ts), date(now))
    private fun date(ts: Long): LocalDate = at(ts).toLocalDate()
    private fun at(ts: Long): ZonedDateTime = Instant.ofEpochMilli(ts).atZone(zone)

    companion object {
        private fun format(pattern: String) = DateTimeFormatter.ofPattern(pattern, Locale.ENGLISH)
        private val Weekday = format("EEE")
        private val DayMonth = format("d MMM")
        private val MonthYear = format("MMM yy")
        private val DayMonthYear = format("d MMM yyyy")

        /** "0:14", "12:05". */
        fun duration(ms: Long): String {
            val seconds = (ms.coerceAtLeast(0) + 500) / 1000
            return "%d:%02d".format(Locale.ENGLISH, seconds / 60, seconds % 60)
        }
    }
}
