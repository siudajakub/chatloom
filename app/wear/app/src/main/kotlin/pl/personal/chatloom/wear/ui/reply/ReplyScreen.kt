// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.reply

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.clickable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.outlined.AutoAwesome
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.EmojiEmotions
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.MoreHoriz
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnScope
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.TransformationSpec
import java.util.concurrent.atomic.AtomicBoolean
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.chat.ChatViewModel
import pl.personal.chatloom.wear.ui.chat.Suggestions
import pl.personal.chatloom.wear.ui.chat.Target
import pl.personal.chatloom.wear.ui.chat.message
import pl.personal.chatloom.wear.ui.chat.newest
import pl.personal.chatloom.wear.ui.chat.target
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.NetworkGlyph
import pl.personal.chatloom.wear.ui.components.RoundText
import pl.personal.chatloom.wear.ui.components.ScreenTitle
import pl.personal.chatloom.wear.ui.components.StayAtTop
import pl.personal.chatloom.wear.ui.components.listPadding
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.components.rememberRowSpec
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.components.rememberTextInput
import pl.personal.chatloom.wear.ui.components.roundRow
import pl.personal.chatloom.wear.ui.components.rowHeight
import pl.personal.chatloom.wear.ui.components.step
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.offline
import pl.personal.chatloom.wear.ui.state.suggestFailureText
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

/**
 * Sends at most one message for the life of the screen it belongs to: every
 * way to send closes that screen, so a second tap has nothing left to send.
 * Only a send the watch could not store gives the screen its turn back; the
 * draft stays until then. [route]: the one whose network the user has read.
 */
@Composable
fun rememberSendOnce(chatId: String, replyTo: String?, route: String?, onSent: () -> Unit): (String) -> Unit {
    val app = LocalApp.current
    val haptics = LocalHapticFeedback.current
    val sent = remember { AtomicBoolean(false) }
    val here = remember { AtomicBoolean(true) }
    DisposableEffect(Unit) { onDispose { here.set(false) } }
    return remember(chatId, replyTo, route, onSent) {
        { text ->
            if (sent.compareAndSet(false, true)) {
                app.sendText(
                    chatId, text, replyTo, route,
                    onStored = {
                        app.setDraft(chatId, null)
                        haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                        if (here.get()) onSent()
                    },
                    onFailed = { sent.set(false) },
                )
            }
        }
    }
}

/** Who gets what is written here, and over which network. */
private data class Aim(val chat: Chat, val target: Target, val offline: Boolean)

@Composable
private fun rememberAim(model: ChatViewModel, replyTo: String?): Aim {
    val app = LocalApp.current
    val open by model.thread.select { it.value?.chat }
    val offline by app.repository.link.select { it.offline }
    val original by model.thread.select(replyTo) { it.message(replyTo) }
    val chat = open ?: app.known[model.chatId] ?: Chat(model.chatId)
    return Aim(chat, chat.target(replyTo, original), offline)
}

@Composable
fun ReplyScreen(
    model: ChatViewModel,
    replyTo: String?,
    onSent: () -> Unit,
    onVoice: () -> Unit,
    onEmoji: (route: String?) -> Unit,
    onActions: () -> Unit,
    onSuggestion: () -> Unit,
) {
    val app = LocalApp.current
    val chatId = model.chatId
    val quickReplies by app.repository.hello.select { it.quickReplies }
    val (chat, target, offline) = rememberAim(model, replyTo)
    val send = rememberSendOnce(chatId, replyTo, target.route, onSent)
    var draft by remember { mutableStateOf(app.draft(chatId)) }
    val write = rememberTextInput("Message") { text ->
        app.setDraft(chatId, text)
        draft = text
    }

    draft?.let { text ->
        ReviewDraft(
            text, chat, target, offline,
            onSend = { send(text) },
            onRewrite = write,
            onDiscard = {
                app.setDraft(chatId, null)
                draft = null
            },
        )
        return
    }

    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    val offered by app.repository.hello.select { it.suggestions }
    val latest by model.suggestions.collectAsStateWithLifecycle()
    val newest by model.thread.select { it.newest }
    // From the cache the newest message may be an old one, and suggestions for it would be thrown away.
    val fresh by model.thread.select { !it.stale && it.newest != null }
    val asked = latest?.takeIf { it.fits(replyTo, newest) }
    val haptics = LocalHapticFeedback.current
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var replaced by remember { mutableIntStateOf(0) }
    LaunchedEffect(replaced) { if (replaced > 0 && !list.isScrollInProgress) list.scrollToItem(FirstSuggestion) }
    val ask: () -> Unit = {
        if (app.claim("suggest:$chatId")) {
            model.suggest(replyTo) { more ->
                // Nobody waits any more behind another screen, a dimmed one or a draft.
                if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && app.draft(chatId) == null) haptics.step()
                if (more) replaced++
            }
        }
    }

    StayAtTop(list, listOf(chat.title, target, offline))
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item(key = "title") { ReplyHeader(chat, target, offline) }
            item(key = "ways") {
                Row(
                    roundRow(spec).fillMaxWidth().padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                ) {
                    // A longer header moves this row to where the screen has no room for words under it.
                    val named = target.quote == null && !offline
                    if (target.voice != null) Way(Icons.Filled.Mic, "Voice".takeIf { named }, "Record a voice message", true, onVoice)
                    Way(Icons.Outlined.Keyboard, "Text".takeIf { named }, "Dictate or type", target.voice == null, write)
                    Way(Icons.Outlined.EmojiEmotions, "Emoji".takeIf { named }, "Send an emoji", false) { onEmoji(target.route) }
                }
            }
            if (offered && chat.suggest) {
                suggestions(asked, canAsk = fresh && !offline, offline, spec, ask) { text ->
                    model.picked = text
                    onSuggestion()
                }
            }
            items(quickReplies.size, key = { "quick$it" }) { index ->
                val text = quickReplies[index]
                ActionButton(
                    text, { send(text) }, rowHeight(spec).semantics { contentDescription = "Send: $text" },
                    transformation = SurfaceTransformation(spec),
                )
            }
            item(key = "options") {
                ActionButton(
                    "Chat options", onActions, rowHeight(spec).padding(top = 6.dp),
                    icon = Icons.Outlined.MoreHoriz, transformation = SurfaceTransformation(spec),
                )
            }
        }
    }
}

/** After the header and the ways to answer. */
private const val FirstSuggestion = 2

/** The button, or what it has brought. A tap on a suggestion only opens it, unlike the quick replies below, hence the tint. */
private fun TransformingLazyColumnScope.suggestions(
    asked: Suggestions?,
    canAsk: Boolean,
    offline: Boolean,
    spec: TransformationSpec,
    onAsk: () -> Unit,
    onPick: (String) -> Unit,
) {
    val texts = asked?.texts.orEmpty()
    // The first takes the very place of the button, so that the list does not move away from it.
    items(texts.size, key = { if (it == 0) "suggest" else "suggestion$it" }) { index ->
        val text = texts[index]
        ActionButton(
            text, { onPick(text) }, rowHeight(spec).semantics { contentDescription = "Suggestion: $text" },
            tinted = true, transformation = SurfaceTransformation(spec),
        )
    }
    item(key = if (texts.isEmpty()) "suggest" else "more") {
        val busy = asked?.busy == true
        val failure = asked?.failure
        val slow = rememberSlow(busy)
        ActionButton(
            when {
                busy -> "Thinking…"
                failure != null -> "Try again"
                texts.isNotEmpty() -> "More"
                else -> "Suggest replies"
            },
            onAsk,
            rowHeight(spec).semantics {
                liveRegion = LiveRegionMode.Polite
                if (texts.isNotEmpty() && !busy && failure == null) contentDescription = "More suggestions"
            },
            icon = Icons.Outlined.AutoAwesome,
            secondary = when {
                failure != null -> suggestFailureText(failure)
                slow -> "This can take a moment"
                offline && !busy -> "Needs your phone"
                else -> null
            },
            // After a failure the tap itself finds out whether the phone is back.
            enabled = !busy && (canAsk || failure != null),
            transformation = SurfaceTransformation(spec),
        )
    }
}

/**
 * A suggestion in full, before it may go out. It is not a draft: a swipe back
 * leads to the others and keeps nothing. Only what the user then writes is one.
 */
@Composable
fun SuggestionScreen(model: ChatViewModel, replyTo: String?, onSent: () -> Unit, onClose: () -> Unit) {
    val app = LocalApp.current
    val (chat, target, offline) = rememberAim(model, replyTo)
    val send = rememberSendOnce(model.chatId, replyTo, target.route, onSent)
    val write = rememberTextInput("Message") { text ->
        app.setDraft(model.chatId, text)
        onClose()
    }
    val text = remember { model.picked }
    // The system has ended the app in between, and the text went with it.
    LaunchedEffect(text) { if (text == null) onClose() }
    if (text != null) ReviewDraft(text, chat, target, offline, onSend = { send(text) }, onRewrite = write, onDiscard = onClose)
}

@Composable
private fun ReplyHeader(chat: Chat, target: Target, offline: Boolean) {
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        // One line, so that the ways to answer stay in view under it; TalkBack hears the whole of it.
        Text(
            if (chat.title.isBlank()) "Reply" else "To ${chat.title}",
            Modifier.padding(horizontal = 16.dp).semantics {
                heading()
                if (chat.title.isNotBlank()) contentDescription = "Reply to ${chat.title}"
            },
            style = Type.Title, color = Ink.Text, maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        SendVia(target.network)
        if (offline) Text("Sends when your phone is back", Modifier.padding(top = 2.dp), style = Type.Meta, color = Ink.Warning, textAlign = TextAlign.Center)
        target.quote?.let {
            Text(
                it,
                Modifier.padding(top = 6.dp).clip(Radius.Card).background(Ink.Selected).padding(horizontal = 12.dp, vertical = 6.dp),
                style = Type.Meta, color = Ink.TextSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun SendVia(network: String?) {
    val name = networkName(network) ?: return
    Row(Modifier.padding(top = 1.dp), verticalAlignment = Alignment.CenterVertically) {
        NetworkGlyph(network!!, 11.dp, color = Ink.TextSecondary, cutout = Ink.Background)
        Spacer(Modifier.width(5.dp))
        Text("via $name", style = Type.Meta, color = Ink.TextSecondary)
    }
}

@Composable
private fun RowScope.Way(icon: ImageVector, label: String?, spoken: String, strong: Boolean, onClick: () -> Unit) {
    Column(
        Modifier.weight(1f, fill = false).clip(Radius.Card).clickable(role = Role.Button, onClick = onClick)
            .semantics(mergeDescendants = true) { contentDescription = spoken },
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(50.dp).clip(Radius.Pill).background(if (strong) LocalPalette.current.accentFill else Ink.Selected), Alignment.Center) {
            Icon(icon, null, Modifier.size(24.dp), tint = if (strong) Color.White else Ink.Text)
        }
        if (label != null) Text(label, Modifier.padding(top = 3.dp).clearAndSetSemantics { }, style = Type.Meta, color = Ink.TextSecondary, maxLines = 1)
    }
}

/** Dictation mishears; what goes out is what stands here. */
@Composable
private fun ReviewDraft(text: String, chat: Chat, target: Target, offline: Boolean, onSend: () -> Unit, onRewrite: () -> Unit, onDiscard: () -> Unit) {
    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    StayAtTop(list, listOf(chat.title, target, offline, text))
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item { ReplyHeader(chat, target, offline) }
            item {
                RoundText(
                    text,
                    Modifier.padding(vertical = 4.dp).clip(RoundedCornerShape(Radius.Bubble))
                        .background(LocalPalette.current.bubble).padding(horizontal = 14.dp, vertical = 9.dp),
                    Type.Message, Color.White,
                )
            }
            item { ActionButton("Send", onSend, rowHeight(spec), filled = true, centered = true, transformation = SurfaceTransformation(spec)) }
            item { ActionButton("Write again", onRewrite, rowHeight(spec), icon = Icons.Outlined.Keyboard, transformation = SurfaceTransformation(spec)) }
            item { ActionButton("Discard", onDiscard, rowHeight(spec), icon = Icons.Outlined.DeleteOutline, transformation = SurfaceTransformation(spec)) }
        }
    }
}

private val CommonEmoji = listOf("👍", "❤️", "😂", "😊", "😮", "😢", "🙏", "🔥", "🎉", "👏", "😘", "🤔", "👌", "😅", "💪")

/** The chat's own reactions first, then the usual ones, each once. */
internal fun emojiChoices(reactions: List<String>): List<String> {
    val seen = HashSet<String>()
    return (reactions + CommonEmoji).filter { seen.add(it.replace("\uFE0F", "")) }.take(18)
}

@Composable
fun EmojiScreen(title: String, emoji: List<String>, chosen: Set<String> = emptySet(), onPick: (String) -> Unit) {
    val list = rememberTransformingLazyColumnState()
    val lines = remember(emoji) { emoji.chunked(3) }
    val spec = rememberRowSpec()
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item { ScreenTitle(title) }
            items(lines.size) { index ->
                Row(roundRow(spec), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    lines[index].forEach { key -> EmojiButton(key, key in chosen) { onPick(key) } }
                }
            }
        }
    }
}

@Composable
fun EmojiButton(key: String, chosen: Boolean, modifier: Modifier = Modifier, onClick: () -> Unit) {
    Box(
        modifier.size(48.dp).clip(Radius.Pill).background(if (chosen) LocalPalette.current.accentTint else Ink.Surface)
            .clickable(role = Role.Button, onClick = onClick)
            .semantics { contentDescription = if (chosen) "$key, yours" else key },
        contentAlignment = Alignment.Center,
    ) { Text(key, style = TextStyle(fontSize = 22.sp), maxLines = 1) }
}
