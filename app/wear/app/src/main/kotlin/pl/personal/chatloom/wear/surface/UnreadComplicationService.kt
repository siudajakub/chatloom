// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Intent
import android.graphics.drawable.Icon
import androidx.wear.watchface.complications.data.ComplicationData
import androidx.wear.watchface.complications.data.ComplicationType
import androidx.wear.watchface.complications.data.MonochromaticImage
import androidx.wear.watchface.complications.data.PlainComplicationText
import androidx.wear.watchface.complications.data.ShortTextComplicationData
import androidx.wear.watchface.complications.datasource.ComplicationRequest
import androidx.wear.watchface.complications.datasource.SuspendingComplicationDataSourceService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import pl.personal.chatloom.wear.R
import pl.personal.chatloom.wear.data.WatchGraph

/** The unread count. There is no natural maximum, so no ranged value is offered. */
class UnreadComplicationService : SuspendingComplicationDataSourceService() {
    override fun getPreviewData(type: ComplicationType): ComplicationData? = data(type, 3)

    override suspend fun onComplicationRequest(request: ComplicationRequest): ComplicationData? {
        val unread = withContext(Dispatchers.IO) {
            // Read from its file here; after that it is in memory.
            WatchGraph.launchToken(applicationContext)
            Surfaces.read(this@UnreadComplicationService).unread
        }
        return data(request.complicationType, unread)
    }

    private fun data(type: ComplicationType, unread: Int): ComplicationData? {
        if (type != ComplicationType.SHORT_TEXT) return null
        val label = unreadLabel(unread)
        return ShortTextComplicationData.Builder(
            text = PlainComplicationText.Builder(label).build(),
            contentDescription = PlainComplicationText.Builder("ChatLoom, $label unread").build(),
        )
            .setMonochromaticImage(MonochromaticImage.Builder(Icon.createWithResource(this, R.drawable.ic_surface_chat)).build())
            .setTapAction(
                PendingIntent.getActivity(
                    this,
                    0,
                    Intent(Intent.ACTION_MAIN).setComponent(ComponentName(this, Surfaces.ACTIVITY))
                        .putExtra(Surfaces.EXTRA_LAUNCH_TOKEN, WatchGraph.launchToken(applicationContext))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                ),
            )
            .build()
    }
}
