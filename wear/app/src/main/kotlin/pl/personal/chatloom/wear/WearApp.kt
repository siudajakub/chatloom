// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.net.Uri
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.navigation.NavBackStackEntry
import androidx.navigation.NavController
import androidx.navigation.NavHostController
import androidx.navigation.NavType
import androidx.navigation.navArgument
import androidx.wear.compose.material3.AppScaffold
import androidx.wear.compose.navigation.SwipeDismissableNavHost
import androidx.wear.compose.navigation.composable
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Hello
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.actions.ActionsScreen
import pl.personal.chatloom.wear.ui.actions.MuteScreen
import pl.personal.chatloom.wear.ui.actions.RemindScreen
import pl.personal.chatloom.wear.ui.chat.ChatScreen
import pl.personal.chatloom.wear.ui.chat.ChatViewModel
import pl.personal.chatloom.wear.ui.chat.ImageScreen
import pl.personal.chatloom.wear.ui.chat.MessageScreen
import pl.personal.chatloom.wear.ui.chat.message
import pl.personal.chatloom.wear.ui.chat.target
import pl.personal.chatloom.wear.ui.chat.toggleReaction
import pl.personal.chatloom.wear.ui.chats.ChatsScreen
import pl.personal.chatloom.wear.ui.chats.ChatsViewModel
import pl.personal.chatloom.wear.ui.chats.FilterScreen
import pl.personal.chatloom.wear.ui.chats.SearchScreen
import pl.personal.chatloom.wear.ui.chats.SearchViewModel
import pl.personal.chatloom.wear.ui.components.Ambient
import pl.personal.chatloom.wear.ui.components.AmbientScreen
import pl.personal.chatloom.wear.ui.components.LocalAmbient
import pl.personal.chatloom.wear.ui.components.LocalImages
import pl.personal.chatloom.wear.ui.components.NoticeOverlay
import pl.personal.chatloom.wear.ui.components.SparingHaptics
import pl.personal.chatloom.wear.ui.components.StatusTimeText
import pl.personal.chatloom.wear.ui.components.back
import pl.personal.chatloom.wear.ui.components.rememberAmbient
import pl.personal.chatloom.wear.ui.components.step
import pl.personal.chatloom.wear.ui.reply.EmojiScreen
import pl.personal.chatloom.wear.ui.reply.ReplyScreen
import pl.personal.chatloom.wear.ui.reply.SuggestionScreen
import pl.personal.chatloom.wear.ui.reply.emojiChoices
import pl.personal.chatloom.wear.ui.rememberMinute
import pl.personal.chatloom.wear.ui.rememberScreenLifecycle
import pl.personal.chatloom.wear.ui.rememberTimes
import pl.personal.chatloom.wear.ui.reply.rememberSendOnce
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.selectAlways
import pl.personal.chatloom.wear.ui.state.GuardContent
import pl.personal.chatloom.wear.ui.theme.ChatLoomTheme
import pl.personal.chatloom.wear.ui.voice.VoiceScreen
import pl.personal.chatloom.wear.ui.voice.VoiceViewModel
import pl.personal.chatloom.wear.ui.voice.VolumeArc
import pl.personal.chatloom.wear.ui.voice.bezelVolume

/** Screen addresses. Everything about one chat sits above its `chat/…` entry, which owns the thread. */
object Routes {
    const val Chats = "chats"
    const val Filter = "filter"
    fun search(query: String? = null) = "search" + query("q" to query)
    fun chat(id: String) = "chat/${Uri.encode(id)}"
    fun reply(id: String, replyTo: String? = null) = "reply/${Uri.encode(id)}" + query("to" to replyTo)

    /** Names no text: that stays in the memory of the open chat. */
    fun suggestion(id: String, replyTo: String? = null) = "suggestion/${Uri.encode(id)}" + query("to" to replyTo)

    /** [route] of the network that the reply screen has just named; this screen names none. */
    fun emoji(id: String, replyTo: String? = null, route: String? = null) = "emoji/${Uri.encode(id)}" + query("to" to replyTo, "via" to route)
    fun voice(id: String, replyTo: String? = null) = "voice/${Uri.encode(id)}" + query("to" to replyTo)
    fun message(id: String, message: String) = "message/${Uri.encode(id)}/${Uri.encode(message)}"
    fun reactions(id: String, message: String) = "reactions/${Uri.encode(id)}/${Uri.encode(message)}"
    fun image(id: String, ref: String) = "image/${Uri.encode(id)}/${Uri.encode(ref)}"
    fun actions(id: String) = "actions/${Uri.encode(id)}"
    fun mute(id: String) = "mute/${Uri.encode(id)}"
    fun remind(id: String) = "remind/${Uri.encode(id)}"

    private fun query(vararg values: Pair<String, String?>): String {
        val given = values.filter { it.second != null }
        return if (given.isEmpty()) "" else given.joinToString("&", "?") { (name, value) -> "$name=${Uri.encode(value)}" }
    }
}

/** [openChat]: chats asked for from outside (tile, complication, notification). */
@Composable
fun WearApp(
    app: AppViewModel,
    openChat: Flow<String> = emptyFlow(),
    navigation: NavHostController = rememberSwipeDismissableNavController(),
    ambient: Ambient = rememberAmbient(),
) {
    val greeting = app.repository.hello
    // Not tied to the lifecycle: a lock taken off a dimmed watch must be known before it lights up.
    val hidden by greeting.selectAlways { it.hidden }
    val look by greeting.select { Hello(accent = it.accent, bubbleTop = it.bubbleTop, bubbleBottom = it.bubbleBottom) }
    val clock = app.services.clock
    val screens = rememberScreenLifecycle(resting = ambient.on)
    val system = LocalHapticFeedback.current
    val haptics = remember(system) { SparingHaptics(system) }
    val leaving = remember(navigation) { Leaving(navigation) }
    DisposableEffect(leaving, haptics) {
        val stop = leaving.watch(haptics::back)
        onDispose(stop)
    }
    LaunchedEffect(hidden) { if (hidden) app.close(Failure.ContentHidden) else app.unhidden() }
    val closed = hidden || app.closed != null
    // The chat list says what happened; every screen above it held content.
    val wiped = remember { mutableIntStateOf(app.wipes) }
    LaunchedEffect(closed, app.wipes) {
        if (closed || wiped.intValue != app.wipes) leaving.pop(Routes.Chats, inclusive = false)
        wiped.intValue = app.wipes
    }
    LaunchedEffect(openChat) {
        openChat.collect { id ->
            if (app.closed == null) navigation.navigate(Routes.chat(id)) { popUpTo(Routes.Chats) }
        }
    }
    LifecycleStartEffect(app, lifecycleOwner = screens) {
        app.player.watch(true)
        onStopOrDispose { app.player.watch(false) }
    }
    ChatLoomTheme(look) {
        CompositionLocalProvider(
            LocalApp provides app,
            LocalImages provides app.images,
            LocalTimes provides rememberTimes(clock, screens),
            LocalNow provides rememberMinute(clock, screens),
            LocalAmbient provides ambient.on,
            LocalHapticFeedback provides haptics,
        ) {
            Box(Modifier.fillMaxSize().bezelVolume(app.player)) {
                CompositionLocalProvider(LocalLifecycleOwner provides screens) {
                    // Covered means covered for TalkBack too.
                    Box(if (ambient.on) Modifier.fillMaxSize().clearAndSetSemantics { } else Modifier.fillMaxSize()) {
                        AppScaffold(timeText = { StatusTimeText(null) }) { Screens(app, navigation, leaving) }
                    }
                }
                VolumeArc(app.player)
                NoticeOverlay(app, Modifier.align(Alignment.BottomCenter))
                // Over the screens, not instead of them: they keep their state and are back at once.
                if (ambient.on) AmbientScreen(clock, ambient.ticks)
            }
        }
    }
}

/**
 * Closes screens for the app, so that a screen the user swiped away can be told
 * from one that closed by itself: only the first gives a tick.
 */
internal class Leaving(private val navigation: NavHostController) {
    private var closing = false
    private var under: String? = null

    fun pop(route: String, inclusive: Boolean): Boolean {
        closing = true
        try {
            return navigation.popBackStack(route, inclusive)
        } finally {
            closing = false
        }
    }

    /** Both ways the library has to swipe back, before and since Wear OS 6, end in a plain pop. */
    fun watch(onSwipedBack: () -> Unit): () -> Unit {
        val listener = NavController.OnDestinationChangedListener { controller, _, _ ->
            val shown = controller.currentBackStackEntry?.id
            if (!closing && shown != null && shown == under) onSwipedBack()
            under = controller.previousBackStackEntry?.id
        }
        navigation.addOnDestinationChangedListener(listener)
        return { navigation.removeOnDestinationChangedListener(listener) }
    }
}

@Composable
private fun Screens(app: AppViewModel, navigation: NavHostController, leaving: Leaving) {
    val haptics = LocalHapticFeedback.current
    val id = listOf(navArgument("id") { type = NavType.StringType })
    fun optional(key: String) = navArgument(key) { type = NavType.StringType; nullable = true; defaultValue = null }
    val to = optional("to")
    fun NavBackStackEntry.text(key: String) = arguments?.getString(key).orEmpty()
    // Each names the screen it closes: the second half of a double tap finds it gone and closes nothing else.
    fun close(route: String) = leaving.pop(route, inclusive = true)
    fun toChat() {
        val open = runCatching { navigation.getBackStackEntry("chat/{id}") }.isSuccess
        leaving.pop(if (open) "chat/{id}" else Routes.Chats, inclusive = false)
    }

    SwipeDismissableNavHost(navigation, Routes.Chats) {
        composable(Routes.Chats) {
            ChatsScreen(
                chatsModel(app, it),
                onChat = { chat -> navigation.navigate(Routes.chat(chat)) { launchSingleTop = true } },
                onActions = { chat -> navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                onFilter = { navigation.navigate(Routes.Filter) { launchSingleTop = true } },
                onSearch = { navigation.navigate(Routes.search()) { launchSingleTop = true } },
            )
        }
        composable(Routes.Filter) { entry ->
            Page(app) {
                val owner = remember(entry) { navigation.getBackStackEntry(Routes.Chats) }
                val model = chatsModel(app, owner)
                val filter by model.state.select { it.filter }
                val unread by app.repository.hello.select { it.unread }
                FilterScreen(filter, unread) {
                    model.select(it)
                    close(Routes.Filter)
                }
            }
        }
        composable("search?q={q}", listOf(optional("q"))) { entry ->
            Page(app) {
                SearchScreen(
                    viewModel(entry) { SearchViewModel(app.repository, createSavedStateHandle()) },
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
                    onVoice = { navigation.navigate(Routes.voice(chat, replyTo)) { launchSingleTop = true } },
                    onEmoji = { navigation.navigate(Routes.emoji(chat, replyTo, it)) { launchSingleTop = true } },
                    onActions = { navigation.navigate(Routes.actions(chat)) { launchSingleTop = true } },
                    onSuggestion = { navigation.navigate(Routes.suggestion(chat, replyTo)) { launchSingleTop = true } },
                )
            }
        }
        composable("suggestion/{id}?to={to}", id + to) { entry ->
            val chat = entry.text("id")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                SuggestionScreen(
                    model, entry.arguments?.getString("to"),
                    onSent = remember(chat) { { toChat() } },
                    onClose = { close("suggestion/{id}?to={to}") },
                )
            }
        }
        composable("emoji/{id}?to={to}&via={via}", id + to + optional("via")) { entry ->
            val chat = entry.text("id")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                val send = rememberSendOnce(
                    chat, entry.arguments?.getString("to"), entry.arguments?.getString("via"), remember(chat) { { toChat() } },
                )
                val reactions = reactionChoices(app, model)
                EmojiScreen("Send emoji", remember(reactions) { emojiChoices(reactions) }, onPick = send)
            }
        }
        composable("voice/{id}?to={to}", id + to) { entry ->
            val chat = entry.text("id")
            val replyTo = entry.arguments?.getString("to")
            val conversation = sharedChatModel(app, navigation, entry, chat)
            val model = viewModel(entry) { VoiceViewModel(app, createSavedStateHandle()) }
            Page(app, conversation) {
                val original by conversation.thread.select(replyTo) { it.message(replyTo) }
                val open by conversation.thread.select { it.value?.chat }
                val target = (open ?: app.known[chat] ?: Chat(chat)).target(replyTo, original)
                VoiceScreen(model, chat, replyTo, target, onSent = { toChat() })
            }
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
                    onWrite = { navigation.navigate(Routes.reply(chat, it)) { launchSingleTop = true } },
                    onGone = { toChat() },
                )
            }
        }
        composable("reactions/{id}/{message}", id) { entry ->
            val chat = entry.text("id")
            val model = sharedChatModel(app, navigation, entry, chat)
            Page(app, model) {
                val id = entry.text("message")
                val message by model.thread.select { loaded -> loaded.value?.messages?.firstOrNull { it.id == id } }
                EmojiScreen(
                    "React", reactionChoices(app, model),
                    chosen = message?.reactions?.filter { it.own }?.map { it.key }?.toSet().orEmpty(),
                ) { key ->
                    message?.let {
                        haptics.step()
                        app.toggleReaction(chat, it, key)
                    }
                    close("reactions/{id}/{message}")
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
                    chat, onDone = { close("actions/{id}") }, onLeaveChat = { leaving.pop(Routes.Chats, inclusive = false) },
                    onMute = { navigation.navigate(Routes.mute(chat)) { launchSingleTop = true } },
                    onRemind = { navigation.navigate(Routes.remind(chat)) { launchSingleTop = true } },
                )
            }
        }
        composable("mute/{id}", id) { entry ->
            Page(app) { MuteScreen(entry.text("id")) { close("actions/{id}") } }
        }
        composable("remind/{id}", id) { entry ->
            Page(app) { RemindScreen(entry.text("id")) { close("actions/{id}") } }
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
    SideEffect { app.ready = true }
    val hidden by app.repository.hello.select { it.hidden }
    if (hidden || app.closed != null) return
    if (model != null) GuardThread(model)
    content()
}

/** On its own, so that a new message does not compose the page around it again. */
@Composable
private fun GuardThread(model: ChatViewModel) {
    val loaded by model.thread.collectAsStateWithLifecycle()
    GuardContent(loaded)
}

/** What this chat allows, or the usual reactions while that is not known. */
@Composable
private fun reactionChoices(app: AppViewModel, model: ChatViewModel): List<String> {
    val own by model.thread.select { it.value?.reactions.orEmpty() }
    val usual by app.repository.hello.select { it.reactions }
    return own.ifEmpty { usual }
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
