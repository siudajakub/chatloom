// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import android.content.Context
import android.util.Log
import java.io.File
import java.io.IOException
import java.security.SecureRandom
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
    private var token: String? = null

    fun repository(context: Context): WatchRepository = substitute ?: dataLayer(context)

    /** For tests and the debug demo; null returns to the phone. Call before the first screen. */
    fun replace(repository: WatchRepository?) {
        substitute = repository
    }

    /** Null while a substitute is in place: real phone events must not mix with it. */
    internal fun forPhoneEvents(context: Context): DataLayerRepository? =
        if (substitute == null) dataLayer(context) else null

    /** For what only matters to a request or a screen: without a repository there is neither. */
    @Synchronized
    internal fun running(): DataLayerRepository? = real.takeIf { substitute == null }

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
            onSnapshot = { tile, complication -> Surfaces.requestUpdate(app, tile, complication) },
            onWaiting = { PhoneBackService.listen(app, it) },
        ).also { real = it }
    }

    internal fun store(context: Context) = WatchStore(File(context.filesDir, "chatloom"))

    /**
     * Goes with the chat id in the intents of the tile and the complication.
     * MainActivity has to be exported for them, and opening a chat can send a
     * read receipt, so an id from another app must not count. Blocking.
     */
    @Synchronized
    fun launchToken(context: Context): String =
        // Outside the store: it has nothing to do with an account or the lock.
        token ?: launchToken(File(context.noBackupFilesDir, "launch-token")).also { token = it }

    internal fun launchToken(file: File): String = readToken(file) ?: newToken().also {
        try {
            file.writeText(it)
        } catch (_: IOException) {
            // Good until this process ends; the next tile gets a new one.
        }
    }

    private fun readToken(file: File): String? = try {
        file.readText().takeIf { it.length == TOKEN_CHARS }
    } catch (_: IOException) {
        null
    }

    private fun newToken(): String {
        val bytes = ByteArray(TOKEN_CHARS / 2)
        SecureRandom().nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    private const val TOKEN_CHARS = 32
}
