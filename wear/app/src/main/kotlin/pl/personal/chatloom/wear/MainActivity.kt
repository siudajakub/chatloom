// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.content.ComponentCallbacks2
import android.content.Intent
import android.os.Bundle
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import java.io.File
import java.security.MessageDigest
import java.time.Clock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import pl.personal.chatloom.wear.data.WatchGraph
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.Services
import pl.personal.chatloom.wear.ui.voice.AndroidPlayer
import pl.personal.chatloom.wear.ui.voice.AndroidRecorder

class MainActivity : ComponentActivity() {
    private val app: AppViewModel by viewModels {
        viewModelFactory { initializer { AppViewModel(androidServices(WatchGraph.repository(applicationContext)), createSavedStateHandle()) } }
    }
    private val openChat = Channel<String>(Channel.CONFLATED)
    private val chatsToOpen = openChat.receiveAsFlow()
    private var opening: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        val splash = installSplashScreen()
        super.onCreate(savedInstanceState)
        // The stored list is usually read within this time, so the first frame already shows it.
        val latest = SystemClock.uptimeMillis() + SplashMs
        splash.setKeepOnScreenCondition { !app.ready && SystemClock.uptimeMillis() < latest }
        // A restored activity already stands where its user left it.
        if (savedInstanceState == null) open(intent)
        setContent { WearApp(app, chatsToOpen) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        open(intent)
    }

    @Suppress("DEPRECATION") // Android 14 and later only send the levels above this one.
    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW && lifecycle.currentState.isAtLeast(Lifecycle.State.CREATED)) app.images.trim()
    }

    /** The last intent wins, also over one whose token is still being read. */
    private fun open(intent: Intent?) {
        opening?.cancel()
        if (intent?.hasExtra(ExtraChatId) != true) return
        opening = lifecycleScope.launch {
            val token = withContext(Dispatchers.IO) { WatchGraph.launchToken(applicationContext) }
            chatToOpen(intent, token)?.let { openChat.trySend(it) }
        }
    }

    companion object {
        const val ExtraChatId = "chatId"
        const val ExtraLaunchToken = "launchToken"
        private const val SplashMs = 300L
    }
}

/**
 * The chat [intent] asks for, if it comes from our own tile or complication.
 * The launcher activity is open to every app on the watch, and an opened chat
 * can send a read receipt, so a stranger gets the chat list only.
 */
internal fun chatToOpen(intent: Intent, token: String): String? {
    val given = intent.getStringExtra(MainActivity.ExtraLaunchToken) ?: return null
    if (token.isEmpty() || !MessageDigest.isEqual(given.toByteArray(), token.toByteArray())) return null
    return intent.getStringExtra(MainActivity.ExtraChatId)?.takeIf { it.isNotBlank() }
}

/** The real microphone, speaker and clock around any [repository]. */
fun ComponentActivity.androidServices(repository: WatchRepository): Services = Services(
    repository = repository,
    clock = Clock.systemDefaultZone(),
    player = AndroidPlayer(applicationContext),
    recorder = { AndroidRecorder(applicationContext) },
    recordings = File(cacheDir, "voice"),
)
