// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.demo

import androidx.navigation.NavHostController
import kotlinx.coroutines.CompletableDeferred
import pl.personal.chatloom.wear.Routes
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Link
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.ui.AppViewModel

/** Every screen worth a picture, by the name `adb` and the screenshot tests use. */
enum class DemoScreen(
    val prepare: (FakeWatchRepository) -> Unit = {},
    private val draft: String? = null,
    /** Called late: addresses need Android, the list of screens does not. */
    private val routes: () -> List<String> = { emptyList() },
    /** A voice note of Anna's that plays. */
    private val playing: String? = null,
    /** What a finger has to touch before the picture; the demo app leaves that to the user. */
    val taps: List<String> = emptyList(),
) {
    Chats,
    ChatsOffline({ it.link.value = Link.PhoneUnreachable }),
    ChatsLoading({ it.block(null, Link.Connecting) }),
    ChatsEmpty({ it.inboxes.getValue(InboxFilter.Main).value = Loaded(Inbox()) }),
    Filter(routes = { listOf(Routes.Filter) }),
    SearchStart(routes = { listOf(Routes.search()) }),
    SearchOffline({ it.link.value = Link.PhoneUnreachable; it.failWith = Failure.PhoneUnreachable }, routes = { listOf(Routes.search("an")) }),
    Search(routes = { listOf(Routes.search("an")) }),
    SearchEmpty(routes = { listOf(Routes.search("Zofia")) }),
    Chat(routes = { listOf(Routes.chat("p:anna")) }),
    ChatGroup(routes = { listOf(Routes.chat("r:trip")) }),
    ChatMedia(routes = { listOf(Routes.chat("r:mama")) }),
    ChatStates(routes = { listOf(Routes.chat("r:leo")) }),
    ChatLong(routes = { listOf(Routes.chat("r:kasia")) }),
    ChatOffline({ it.link.value = Link.PhoneUnreachable }, routes = { listOf(Routes.chat("p:anna")) }),
    ChatWaiting({ it.link.value = Link.PhoneUnreachable; it.queue("p:anna", "Running late", "Order me a tea?") }, routes = { listOf(Routes.chat("p:anna")) }),
    ChatLoading({ it.threadState("p:anna").value = Loaded(null) }, routes = { listOf(Routes.chat("p:anna")) }),
    Reply(routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }),
    ReplyQuote(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a3"), Routes.reply("p:anna", "a3")) }),
    ReplyDraft(draft = "I'm running ten minutes late, sorry!", routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }),
    ReplyOffline({ it.link.value = Link.PhoneUnreachable }, routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }),
    ReplySuggestBusy({ it.holdSuggest = CompletableDeferred() }, routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }, taps = listOf("Suggest replies")),
    ReplySuggestions(routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }, taps = listOf("Suggest replies")),
    ReplySuggestionsLong({ it.suggestions = it.data.longSuggestions }, routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }, taps = listOf("Suggest replies")),
    ReplySuggestFailed({ it.failWith = Failure.Timeout }, routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }, taps = listOf("Suggest replies")),
    ReplySuggestionReview(routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna")) }, taps = listOf("Suggest replies", "I might be five minutes late")),
    Emoji(routes = { listOf(Routes.chat("p:anna"), Routes.reply("p:anna"), Routes.emoji("p:anna")) }),
    Voice(routes = { listOf(Routes.chat("p:anna"), Routes.voice("p:anna")) }),
    VoiceReply(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a3"), Routes.reply("p:anna", "a3"), Routes.voice("p:anna", "a3")) }),
    Message(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a9")) }),
    MessageVoice(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a6")) }),
    MessagePlaying(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a6")) }, playing = "a6"),
    ChatPlaying(routes = { listOf(Routes.chat("p:anna")) }, playing = "a6"),
    MessageTranscribe(routes = { listOf(Routes.chat("r:mama"), Routes.message("r:mama", "m7")) }),
    MessagePhoto(routes = { listOf(Routes.chat("r:trip"), Routes.message("r:trip", "t2")) }),
    MessagePoll(routes = { listOf(Routes.chat("r:trip"), Routes.message("r:trip", "t5")) }),
    MessageFailed(routes = { listOf(Routes.chat("r:leo"), Routes.message("r:leo", "l4")) }),
    MessageWaiting({ it.link.value = Link.PhoneUnreachable; it.queue("p:anna", "Running late") }, routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "local:1")) }),
    MessageRefused({ it.refuse("p:anna", "a3") }, routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "local:1")) }),
    Reactions(routes = { listOf(Routes.chat("p:anna"), Routes.message("p:anna", "a8"), Routes.reactions("p:anna", "a8")) }),
    Image(routes = { listOf(Routes.chat("r:trip"), Routes.image("r:trip", "photo:cabin")) }),
    Actions(routes = { listOf(Routes.actions("p:anna")) }),
    Mute(routes = { listOf(Routes.actions("p:anna"), Routes.mute("p:anna")) }),
    Remind(routes = { listOf(Routes.actions("p:anna"), Routes.remind("p:anna")) }),
    Hidden({ it.block(null, hidden = true) }),
    SignedOut({ it.block(Failure.SignedOut) }),
    Disabled({ it.block(Failure.Disabled) }),
    NoPhoneApp({ it.block(Failure.NoPhoneApp, Link.NoPhoneApp) }),
    PhoneUnreachable({ it.block(Failure.PhoneUnreachable, Link.PhoneUnreachable) }),
    NotReady({ it.block(Failure.NotReady) }),
    NeedsReview({ it.block(Failure.NeedsReview) }),
    ;

    fun open(app: AppViewModel, navigation: NavHostController) {
        draft?.let { app.setDraft("p:anna", it) }
        app.repository.let { it as FakeWatchRepository }.data.main.forEach { app.known[it.id] = it }
        routes().forEach { navigation.navigate(it) }
        playing?.let { app.player.toggle(it) { app.repository.voiceAudio("p:anna", it) } }
    }

    companion object {
        /** Case does not matter; anything unknown shows the chat list. */
        fun of(name: String?): DemoScreen = entries.firstOrNull { it.name.equals(name, ignoreCase = true) } ?: Chats
    }
}
