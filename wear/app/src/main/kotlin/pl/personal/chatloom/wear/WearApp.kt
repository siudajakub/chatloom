// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.net.Uri
import android.text.format.DateFormat
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.navigation.NavBackStackEntry
import androidx.navigation.NavHostController
import androidx.navigation.NavType
import androidx.navigation.navArgument
import androidx.wear.compose.material3.AppScaffold
import androidx.wear.compose.navigation.SwipeDismissableNavHost
import androidx.wear.compose.navigation.composable
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import java.time.Clock
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.actions.ActionsScreen
import pl.personal.chatloom.wear.ui.actions.MuteScreen
import pl.personal.chatloom.wear.ui.actions.RemindScreen
import pl.personal.chatloom.wear.ui.chat.ChatScreen
import pl.personal.chatloom.wear.ui.chat.ChatViewModel
import pl.personal.chatloom.wear.ui.chat.ImageScreen
import pl.personal.chatloom.wear.ui.chat.MessageScreen
import pl.personal.chatloom.wear.ui.chat.toggleReaction
import pl.personal.chatloom.wear.ui.chats.ChatsScreen
import pl.personal.chatloom.wear.ui.chats.ChatsViewModel
import pl.personal.chatloom.wear.ui.chats.FilterScreen
import pl.personal.chatloom.wear.ui.chats.SearchScreen
import pl.personal.chatloom.wear.ui.chats.SearchViewModel
import pl.personal.chatloom.wear.ui.components.AmbientScreen
import pl.personal.chatloom.wear.ui.components.LocalAmbient
import pl.personal.chatloom.wear.ui.components.LocalImages
import pl.personal.chatloom.wear.ui.components.NoticeOverlay
import pl.personal.chatloom.wear.ui.components.StatusTimeText
import pl.personal.chatloom.wear.ui.components.rememberAmbient
import pl.personal.chatloom.wear.ui.reply.EmojiScreen
import pl.personal.chatloom.wear.ui.reply.ReplyScreen
import pl.personal.chatloom.wear.ui.reply.emojiChoices
import pl.personal.chatloom.wear.ui.reply.rememberSendOnce
import pl.personal.chatloom.wear.ui.state.GuardContent
import pl.personal.chatloom.wear.ui.theme.ChatLoomTheme
import pl.personal.chatloom.wear.ui.voice.VoiceFormat
import pl.personal.chatloom.wear.ui.voice.VoiceScreen
import pl.personal.chatloom.wear.ui.voice.VoiceViewModel

/** Screen addresses. Everything about one chat sits above its `chat/…` entry, which owns the thread. */
object Routes {
    const val Chats = "chats"
    const val Filter = "filter"
    fun search(query: String) = "search/${Uri.encode(query)}"
    fun chat(id: String) = "chat/${Uri.encode(id)}"
    fun reply(id: String, replyTo: String? = null) = "reply/${Uri.encode(id)}" + (replyTo?.let { "?to=${Uri.encode(it)}" } ?: "")
    fun emoji(id: String, replyTo: String? = null) = "emoji/${Uri.encode(id)}" + (replyTo?.let { "?to=${Uri.encode(it)}" } ?: "")
    fun voice(id: String, format: VoiceFormat) = "voice/${Uri.encode(id)}/${format.name}"
    fun message(id: String, message: String) = "message/${Uri.encode(id)}/${Uri.encode(message)}"
    fun reactions(id: String, message: String) = "reactions/${Uri.encode(id)}/${Uri.encode(message)}"
    fun image(id: String, ref: String) = "image/${Uri.encode(id)}/${Uri.encode(ref)}"
    fun actions(id: String) = "actions/${Uri.encode(id)}"
    fun mute(id: String) = "mute/${Uri.encode(id)}"
    fun remind(id: String) = "remind/${Uri.encode(id)}"
}

/** [openChat]: chats asked for from outside (tile, complication, notification). */
@Composable
fun WearApp(
    app: AppViewModel,
    openChat: Flow<String> = emptyFlow(),
    navigation: NavHostController = rememberSwipeDismissableNavController(),
    ambient: Boolean = rememberAmbient(),
) {
    val hello by app.repository.hello.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val clock = app.services.clock
    val times = remember(clock) { Times(clock.zone, DateFormat.is24HourFormat(context)) }
    val now by rememberMinute(clock)
    val haptics = LocalHapticFeedback.current
    LaunchedEffect(hello.hidden) { if (hello.hidden) app.close(Failure.ContentHidden) else app.unhidden() }
    val closed = hello.hidden || app.closed != null
    // The chat list says what happened; every screen above it held content.
    val wiped = remember { mutableIntStateOf(app.wipes) }
    LaunchedEffect(closed, app.wipes) {
        if (closed || wiped.intValue != app.wipes) navigation.popBackStack(Routes.Chats, inclusive = false)
        wiped.intValue = app.wipes
    }
    LaunchedEffect(openChat) {
        openChat.collect { id ->
            if (app.closed == null) navigation.navigate(Routes.chat(id)) { popUpTo(Routes.Chats) }
        }
    }
    ChatLoomTheme(hello) {
        CompositionLocalProvider(
            LocalApp provides app,
            LocalImages provides app.images,
            LocalTimes provides times,
            LocalNow provides now,
            LocalAmbient provides ambient,
            LocalHapticFeedback provides remember(haptics) { SparingHaptics(haptics) },
        ) {
            Box(Modifier.fillMaxSize()) {
                // Covered means covered for TalkBack too.
                Box(if (ambient) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) {
                    AppScaffold(timeText = { StatusTimeText(null) }) { Screens(app, navigation) }
                }
                NoticeOverlay(app, Modifier.align(Alignment.BottomCenter))
                // Over the screens, not instead of them: they keep their state and are back at once.
                if (ambient) AmbientScreen()
            }
        }
    }
}

/** The watch vibrates for a send and for an error; nothing else is worth a buzz on the wrist. */
private class SparingHaptics(private val inner: HapticFeedback) : HapticFeedback {
    override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) {
        if (hapticFeedbackType == HapticFeedbackType.Confirm || hapticFeedbackType == HapticFeedbackType.Reject) {
            inner.performHapticFeedback(hapticFeedbackType)
        }
    }
}

@Composable
private fun rememberMinute(clock: Clock) = produceState(clock.millis(), clock) {
    while (true) {
        value = clock.millis()
        delay(60_000 - value % 60_000)
    }
}

@Composable
private fun Screens(app: AppViewModel, navigation: NavHostController) {
    val id = listOf(navArgument("id") { type = NavType.StringType })
    val to = navArgument("to") { type = NavType.StringType; nullable = true; defaultValue = null }
    fun NavBackStackEntry.text(key: String) = arguments?.getString(key).orEmpty()
    fun back() = navigation.popBackStack()
    fun toChat() {
        if (!navigation.popBackStack("chat/{id}", inclusive = false)) navigation.popBackStack(Routes.Chats, false)
    }

    SwipeDismissableNavHost(navigation, Routes.Chats) {
        composable(Routes.Chats) {
            ChatsScreen(
                chatsModel(app, it),
                onChat = { chat -> navigation.navigate(Routes.chat(chat)) { launchSingleTop = true } },
                onActions = { chat -> navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                onFilter = { navigation.navigate(Routes.Filter) { launchSingleTop = true } },
                onSearch = { query -> navigation.navigate(Routes.search(query)) },
            )
        }
        composable(Routes.Filter) { entry ->
            Page(app) {
                val owner = remember(entry) { navigation.getBackStackEntry(Routes.Chats) }
                val model = chatsModel(app, owner)
                val state by model.state.collectAsStateWithLifecycle()
                val hello by app.repository.hello.collectAsStateWithLifecycle()
                FilterScreen(state.filter, hello.unread) {
                    model.select(it)
                    back()
                }
            }
        }
        composable("search/{query}") { entry ->
            val query = entry.text("query")
            Page(app) {
                SearchScreen(
                    viewModel(entry) { SearchViewModel(app.repository, query) }, query,
                    onChat = { chat -> navigation.navigate(Routes.chat(chat)) { launchSingleTop = true } },
                    onActions = { chat -> navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                )
            }
        }
        composable("chat/{id}", id) { entry ->
            val chat = entry.text("id")
            val model = chatModel(app, entry, chat)
            Page(app, model) {
                ChatScreen(
                    model,
                    onReply = remember(chat) { { navigation.navigate(Routes.reply(chat)) { launchSingleTop = true } } },
                    onMessage = { navigation.navigate(Routes.message(chat, it)) { launchSingleTop = true } },
                    onActions = { navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                )
            }
        }
        composable("reply/{id}?to={to}", id + to) { entry ->
            val chat = entry.text("id")
            val replyTo = entry.arguments?.getString("to")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                ReplyScreen(
                    model, replyTo,
                    onSent = remember(chat) { { toChat() } },
                    onVoice = {
                        VoiceFormat.of((model.thread.value.value?.chat ?: app.known[chat])?.voice.orEmpty())
                            ?.let { navigation.navigate(Routes.voice(chat, it)) { launchSingleTop = true } }
                    },
                    onEmoji = { navigation.navigate(Routes.emoji(chat, replyTo)) { launchSingleTop = true } },
                    onActions = { navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                )
            }
        }
        composable("emoji/{id}?to={to}", id + to) { entry ->
            val chat = entry.text("id")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                val send = rememberSendOnce(chat, entry.arguments?.getString("to"), remember(chat) { { toChat() } })
                val thread by model.thread.collectAsStateWithLifecycle()
                val hello by app.repository.hello.collectAsStateWithLifecycle()
                EmojiScreen("Send emoji", emojiChoices(thread.value?.reactions?.ifEmpty { null } ?: hello.reactions), onPick = send)
            }
        }
        composable("voice/{id}/{format}", id) { entry ->
            val chat = entry.text("id")
            val model = viewModel(entry) { VoiceViewModel(app, VoiceFormat.valueOf(entry.text("format")), createSavedStateHandle()) }
            Page(app, sharedChatModel(app, navigation, entry, chat)) { VoiceScreen(model, chat, onSent = { toChat() }) }
        }
        composable("message/{id}/{message}", id) { entry ->
            val chat = entry.text("id")
            val message = entry.text("message")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                MessageScreen(
                    model, message,
                    onReply = { navigation.navigate(Routes.reply(chat, message)) { launchSingleTop = true } },
                    onImage = { navigation.navigate(Routes.image(chat, it)) { launchSingleTop = true } },
                    onMoreReactions = { navigation.navigate(Routes.reactions(chat, message)) { launchSingleTop = true } },
                    onGone = { toChat() },
                )
            }
        }
        composable("reactions/{id}/{message}", id) { entry ->
            val chat = entry.text("id")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                val thread by model.thread.collectAsStateWithLifecycle()
                val hello by app.repository.hello.collectAsStateWithLifecycle()
                val message = thread.value?.messages?.firstOrNull { it.id == entry.text("message") }
                EmojiScreen(
                    "React", (thread.value?.reactions?.ifEmpty { null } ?: hello.reactions),
                    chosen = message?.reactions?.filter { it.own }?.map { it.key }?.toSet().orEmpty(),
                ) { key ->
                    message?.let { app.toggleReaction(chat, it, key) }
                    back()
                }
            }
        }
        composable("image/{id}/{ref}", id) { entry ->
            Page(app, sharedChatModel(app, navigation, entry, entry.text("id"))) { ImageScreen(entry.text("ref")) }
        }
        composable("actions/{id}", id) { entry ->
            val chat = entry.text("id")
            Page(app) {
                ActionsScreen(
                    chat, onDone = { back() }, onLeaveChat = { navigation.popBackStack(Routes.Chats, false) },
                    onMute = { navigation.navigate(Routes.mute(chat)) { launchSingleTop = true } },
                    onRemind = { navigation.navigate(Routes.remind(chat)) { launchSingleTop = true } },
                )
            }
        }
        composable("mute/{id}", id) { entry ->
            Page(app) { MuteScreen(entry.text("id")) { navigation.popBackStack("actions/{id}", true) } }
        }
        composable("remind/{id}", id) { entry ->
            Page(app) { RemindScreen(entry.text("id")) { navigation.popBackStack("actions/{id}", true) } }
        }
    }
}

/**
 * Any screen above the chat list. Once content is closed it leaves the
 * composition in the same frame, with every picture and text it remembered;
 * the navigation back to the list may take its time after that.
 */
@Composable
private fun Page(app: AppViewModel, model: ChatViewModel? = null, content: @Composable () -> Unit) {
    val hello by app.repository.hello.collectAsStateWithLifecycle()
    if (hello.hidden || app.closed != null) return
    if (model != null) {
        val loaded by model.thread.collectAsStateWithLifecycle()
        GuardContent(loaded)
    }
    content()
}

@Composable
private fun chatsModel(app: AppViewModel, owner: NavBackStackEntry): ChatsViewModel =
    viewModel(owner) { ChatsViewModel(app.repository, createSavedStateHandle(), app::report) }

@Composable
private fun chatModel(app: AppViewModel, owner: NavBackStackEntry, chat: String): ChatViewModel =
    viewModel(owner, key = chat) { ChatViewModel(app.repository, chat, app::report) }

/** The chat's own instance when the chat is open below, a fresh one otherwise. */
@Composable
private fun sharedChatModel(app: AppViewModel, navigation: NavHostController, entry: NavBackStackEntry, chat: String): ChatViewModel {
    val owner = remember(entry) {
        runCatching { navigation.getBackStackEntry("chat/{id}") }.getOrNull()?.takeIf { it.arguments?.getString("id") == chat } ?: entry
    }
    return chatModel(app, owner, chat)
}
