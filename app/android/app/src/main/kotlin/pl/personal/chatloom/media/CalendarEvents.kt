// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.media

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.provider.CalendarContract

/**
 * `insertCalendarEvent`: the calendar app's "new event" screen with the
 * event of a message filled in. The person saves it there, so ChatLoom
 * needs no calendar permission. False when no calendar app is installed.
 */
object CalendarEvents {
    private const val MAX_TEXT = 8000

    fun insert(
        context: Context,
        title: String,
        start: Long,
        end: Long?,
        location: String?,
        description: String?,
    ): Boolean {
        val intent = Intent(Intent.ACTION_INSERT, CalendarContract.Events.CONTENT_URI).apply {
            putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, start)
            if (end != null && end > start) putExtra(CalendarContract.EXTRA_EVENT_END_TIME, end)
            putExtra(CalendarContract.Events.TITLE, title.take(MAX_TEXT))
            location?.let { putExtra(CalendarContract.Events.EVENT_LOCATION, it.take(MAX_TEXT)) }
            description?.let { putExtra(CalendarContract.Events.DESCRIPTION, it.take(MAX_TEXT)) }
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            context.startActivity(intent)
            true
        } catch (e: ActivityNotFoundException) {
            false
        }
    }
}
