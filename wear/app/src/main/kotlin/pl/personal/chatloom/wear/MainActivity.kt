// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import java.io.File
import java.security.MessageDigest
import java.time.Clock
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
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

    override fun onCreate(savedInstanceState: Bundle?) {
        installSplashScreen()
        super.onCreate(savedInstanceState)
        // A restored activity already stands where its user left it.
        if (savedInstanceState == null) open(intent)
        setContent { WearApp(app, openChat.receiveAsFlow()) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        open(intent)
    }

    private fun open(intent: Intent?) {
        if (intent?.hasExtra(ExtraChatId) != true) return
        chatToOpen(intent, WatchGraph.launchToken(applicationContext))?.let(openChat::trySend)
    }

    companion object {
        const val ExtraChatId = "chatId"
        const val ExtraLaunchToken = "launchToken"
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
