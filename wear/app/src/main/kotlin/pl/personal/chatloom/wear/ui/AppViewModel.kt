// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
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
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Recording
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.components.ImageStore
import pl.personal.chatloom.wear.ui.state.closes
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
    private var sends = 0L
    private val running = HashSet<String>()
    private val tapped = HashMap<String, Long>()

    /** The first screen has something to say; until then the splash stays, for a moment. */
    @Volatile var ready = false

    /** Set while the phone refuses all content: hidden, signed out or switched off. */
    var closed by mutableStateOf<Failure?>(null)
        private set

    /** Grows each time everything was taken off the watch's screen. */
    var wipes by mutableIntStateOf(0)
        private set
    private var inboxAtClose: Long? = null
    private val wipers = LinkedHashSet<() -> Unit>()
    private var handing: File? = null

    /** What was dictated or typed but not sent, per chat. */
    fun draft(chatId: String): String? = saved[DraftPrefix + chatId]

    fun setDraft(chatId: String, text: String?) {
        if (closed != null && text != null) return
        if (text.isNullOrBlank()) saved.remove<String>(DraftPrefix + chatId) else saved[DraftPrefix + chatId] = text
    }

    fun say(text: String, error: Boolean = false) {
        notice = Notice(text, error, ++notices)
    }

    fun clearNotice(shown: Notice) {
        if (notice?.id == shown.id) notice = null
    }

    /**
     * One place for every action: true if [key] is not in flight and was not
     * tapped a moment ago. The second half of a double tap often comes when a
     * quick answer has already ended the first.
     */
    private fun claim(key: String): Boolean {
        val now = SystemClock.elapsedRealtime()
        if (key in running || tapped[key]?.let { now - it < DoubleTapMs } == true) return false
        tapped[key] = now
        return true
    }

    /**
     * Runs one action at a time per [key], so a double tap acts once. [failed]
     * is the start of the message: "Couldn't mute".
     */
    fun act(
        key: String,
        failed: String,
        onOk: () -> Unit = {},
        onFailed: () -> Unit = {},
        explain: (Failure) -> String = ::failureText,
        action: suspend WatchRepository.() -> Outcome<*>,
    ) {
        if (!claim(key)) return
        running += key
        viewModelScope.launch {
            try {
                when (val result = repository.action()) {
                    is Outcome.Ok -> onOk()
                    is Outcome.Failed -> {
                        onFailed()
                        if (result.reason.closes && closed != result.reason) close(result.reason) else say("$failed. ${explain(result.reason)}", error = true)
                    }
                }
            } finally {
                running -= key
            }
        }
    }

    /** The same message again, under the same action id. False for the rest of a double tap. */
    fun retry(chatId: String, messageId: String): Boolean {
        if (!claim("retry:$messageId")) return false
        repository.retry(chatId, messageId)
        return true
    }

    fun update(chatId: String, change: (Chat) -> Chat) {
        known[chatId]?.let { known[chatId] = change(it) }
    }

    /** Stored on the watch is enough to call it sent: from there on it survives a restart and a lost phone. */
    fun sendText(chatId: String, text: String, replyTo: String?, route: String?, onStored: () -> Unit, onFailed: () -> Unit): Unit =
        act("send:${++sends}", NotStored, onStored, onFailed, { StoreAdvice }) { sendText(chatId, text, replyTo, route) }

    fun sendVoice(chatId: String, recording: Recording, replyTo: String?, route: String?, onStored: () -> Unit, onFailed: () -> Unit) {
        handing = recording.file
        act("send:${++sends}", NotStored, { handing = null; onStored() }, { handing = null; onFailed() }, { if (it == Failure.Unsupported) NoVoice else StoreAdvice }) {
            sendVoice(chatId, recording, replyTo, route)
        }
    }

    /** Takes everything off the screen and out of memory, because of [reason]. */
    fun close(reason: Failure) {
        if (closed == reason) return
        closed = reason
        inboxAtClose = null
        wipe()
    }

    /** [reason] of any answer; most of them close nothing. */
    fun report(reason: Failure) {
        if (reason.closes) close(reason)
    }

    fun unhidden() {
        if (closed == Failure.ContentHidden) closed = null
    }

    /**
     * Opens again once the phone has sent a list of its own accord after the
     * close. The list that was on the screen before proves nothing.
     */
    fun inboxAnswered(inbox: Loaded<Inbox>) {
        if (closed == null) return
        val stamp = inbox.value?.updatedAt ?: NoInbox
        val before = inboxAtClose
        when {
            inbox.error != null || inbox.value == null -> inboxAtClose = NoInbox
            before == null -> inboxAtClose = stamp
            !inbox.stale && inbox.value?.hidden != true && stamp != before -> closed = null
        }
    }

    /** For content that lives outside this class; returns the way to forget [action] again. */
    fun onWipe(action: () -> Unit): () -> Unit {
        wipers += action
        return { wipers -= action }
    }

    fun wipe() {
        player.stop()
        wipers.toList().forEach { it() }
        images.clear()
        known.clear()
        tapped.clear()
        notice = null
        saved.keys().filter { it.startsWith(DraftPrefix) }.forEach { saved.remove<String>(it) }
        services.recordings.listFiles()?.forEach { if (it != handing) it.delete() }
        wipes++
    }

    override fun onCleared() = player.stop()

    private companion object {
        const val DraftPrefix = "draft:"
        const val NoInbox = -1L
        const val DoubleTapMs = 600L
        const val NotStored = "Not sent"
        const val NoVoice = "This network doesn't take voice messages"
        const val StoreAdvice = "The watch couldn't save it, try again"
    }
}

val LocalApp = staticCompositionLocalOf<AppViewModel> { error("No AppViewModel") }
val LocalTimes = staticCompositionLocalOf<Times> { error("No Times") }
