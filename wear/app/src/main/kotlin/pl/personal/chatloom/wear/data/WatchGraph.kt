// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import android.content.Context
import android.util.Log
import java.io.File
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import pl.personal.chatloom.wear.BuildConfig
import pl.personal.chatloom.wear.surface.Surfaces

/** One repository per process: the activity, the tile and the listener service share its memory and its files. */
object WatchGraph {
    @Volatile
    private var substitute: WatchRepository? = null
    private var real: DataLayerRepository? = null

    fun repository(context: Context): WatchRepository = substitute ?: dataLayer(context)

    /** For tests and the debug demo; null returns to the phone. Call before the first screen. */
    fun replace(repository: WatchRepository?) {
        substitute = repository
    }

    /** Null while a substitute is in place: real phone events must not mix with it. */
    internal fun forPhoneEvents(context: Context): DataLayerRepository? =
        if (substitute == null) dataLayer(context) else null

    @Synchronized
    private fun dataLayer(context: Context): DataLayerRepository = real ?: run {
        val app = context.applicationContext
        // Never the message: it could quote a chat.
        val onError = CoroutineExceptionHandler { _, e -> Log.w("ChatLoomWear", "Task failed: ${e.javaClass.simpleName}") }
        DataLayerRepository(
            transport = GmsPhoneTransport(app),
            store = store(app),
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Default + onError),
            io = Dispatchers.IO.limitedParallelism(1),
            appVersion = BuildConfig.VERSION_NAME,
            onSnapshot = { Surfaces.requestUpdate(app) },
        ).also { real = it }
    }

    internal fun store(context: Context) = WatchStore(File(context.filesDir, "chatloom"))
}
