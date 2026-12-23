// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import java.io.File
import java.time.Clock
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.components.ImageStore
import pl.personal.chatloom.wear.ui.state.failureText
import pl.personal.chatloom.wear.ui.voice.PlayerEngine
import pl.personal.chatloom.wear.ui.voice.RecorderEngine
import pl.personal.chatloom.wear.ui.voice.VoicePlayer

/** Everything the screens need from outside, replaceable in tests and in the demo. */
class Services(
    val repository: WatchRepository,
    val clock: Clock,
    val player: PlayerEngine,
    val recorder: () -> RecorderEngine,
    val recordings: File,
)

data class Notice(val text: String, val error: Boolean, val id: Long)

/** Lives as long as the app is open: actions outlive the screen that started them. */
class AppViewModel(val services: Services, private val saved: SavedStateHandle) : ViewModel() {
    val repository get() = services.repository
    val images = ImageStore(services.repository)
    val player = VoicePlayer(services.player, viewModelScope, { say(it, error = true) }, ::failureText)

    /** Chats seen in any list, so an actions screen opens without asking the phone again. */
    val known = mutableStateMapOf<String, Chat>()

    var notice by mutableStateOf<Notice?>(null)
        private set
    private var notices = 0L
    private val running = HashSet<String>()

    /** What was dictated or typed but not sent, per chat. */
    fun draft(chatId: String): String? = saved[DraftPrefix + chatId]

    fun setDraft(chatId: String, text: String?) {
        if (text.isNullOrBlank()) saved.remove<String>(DraftPrefix + chatId) else saved[DraftPrefix + chatId] = text
    }

    fun say(text: String, error: Boolean = false) {
        notice = Notice(text, error, ++notices)
    }

    fun clearNotice(shown: Notice) {
        if (notice?.id == shown.id) notice = null
    }

    /**
     * Runs one action at a time per [key], so a double tap acts once. [failed]
     * is the start of the message: "Couldn't mute".
     */
    fun act(key: String, failed: String, onOk: () -> Unit = {}, action: suspend WatchRepository.() -> Outcome<*>) {
        if (!running.add(key)) return
        viewModelScope.launch {
            try {
                when (val result = repository.action()) {
                    is Outcome.Ok -> onOk()
                    is Outcome.Failed -> say("$failed. ${failureText(result.reason)}", error = true)
                }
            } finally {
                running -= key
            }
        }
    }

    fun update(chatId: String, change: (Chat) -> Chat) {
        known[chatId]?.let { known[chatId] = change(it) }
    }

    override fun onCleared() = player.stop()

    private companion object {
        const val DraftPrefix = "draft:"
    }
}

val LocalApp = staticCompositionLocalOf<AppViewModel> { error("No AppViewModel") }
val LocalTimes = staticCompositionLocalOf<Times> { error("No Times") }

/** Minute-precise "now" for ages and separators. */
val LocalNow = androidx.compose.runtime.compositionLocalOf { 0L }
