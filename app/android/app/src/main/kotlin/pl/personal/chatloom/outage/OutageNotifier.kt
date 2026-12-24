// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import pl.personal.chatloom.MainActivity
import pl.personal.chatloom.R

/**
 * One notification per outage, replaced by "Works again"; several at once
 * stand together in one group and make one sound at most.
 */
internal class OutageNotifier(private val context: Context) {
    private val manager = NotificationManagerCompat.from(context)

    /** Posts alerts for [codes]; false when Android does not let the app notify. */
    fun alert(codes: List<String>, quiet: Boolean): Boolean {
        if (codes.isEmpty()) return true
        return codes.withIndex().all { (index, code) ->
            // One sound for all of them.
            OutageText.of(code)?.let { post(code, it, silent = quiet || index > 0) } ?: true
        }
    }

    fun recovered(codes: List<String>) {
        for (code in codes) post(code, OutageText.recovered(code), silent = true)
    }

    /** Holds the group together while it has at least two notifications ([codes]). */
    fun group(codes: Collection<String>) {
        if (codes.toSet().size < 2) return manager.cancel(TAG, SUMMARY_ID)
        val text = OutageText.of(codes.first()) ?: return
        notify(SUMMARY_ID, builder(codes.first(), SUMMARY_ID, "Several things need attention", text.title, true)
            .setGroupSummary(true))
    }

    fun cancel(codes: Collection<String>) {
        for (code in codes) manager.cancel(TAG, idOf(code))
        manager.cancel(TAG, SUMMARY_ID)
    }

    private fun post(code: String, text: OutageText, silent: Boolean): Boolean =
        notify(idOf(code), builder(code, idOf(code), text.title, text.body, silent))

    private fun builder(code: String, id: Int, title: String, body: String, silent: Boolean) =
        NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.notifications_icon)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setCategory(NotificationCompat.CATEGORY_ERROR)
            // Fixed sentences without content: fine on the lock screen.
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setGroup(GROUP)
            .setSilent(silent)
            .setContentIntent(tap(code, id))

    private fun tap(code: String, id: Int): PendingIntent = PendingIntent.getActivity(
        context,
        id,
        Intent(context, MainActivity::class.java)
            .setAction(TAP_ACTION)
            .putExtra(TAP_CODE, code)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    private fun notify(id: Int, builder: NotificationCompat.Builder): Boolean {
        // Without the permission nothing is lost: the outage stays "not shown"
        // and is posted by a later look if it still lasts.
        if (!manager.areNotificationsEnabled()) return false
        return try {
            manager.createNotificationChannel(
                NotificationChannelCompat.Builder(CHANNEL, NotificationManagerCompat.IMPORTANCE_DEFAULT)
                    .setName("ChatLoom problems")
                    .setDescription("When messages, transcripts or notifications stop working")
                    .build(),
            )
            manager.notify(TAG, id, builder.build())
            true
        } catch (_: SecurityException) {
            false
        }
    }

    companion object {
        const val TAP_ACTION = "pl.personal.chatloom.OUTAGE"
        const val TAP_CODE = "outage_code"
        private const val CHANNEL = "chatloom_problems"
        private const val GROUP = "chatloom_problems"
        private const val TAG = "outage"
        private const val SUMMARY_ID = 0

        /** Stable per code. The tag keeps it apart from the ids of messages. */
        private fun idOf(code: String) = code.hashCode().let { if (it == SUMMARY_ID) 1 else it }
    }
}
