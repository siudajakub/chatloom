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
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.EmojiEmotions
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.MoreHoriz
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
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
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import java.util.concurrent.atomic.AtomicBoolean
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.chat.ChatViewModel
import pl.personal.chatloom.wear.ui.chat.summary
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.NetworkGlyph
import pl.personal.chatloom.wear.ui.components.RoundText
import pl.personal.chatloom.wear.ui.components.ScreenTitle
import pl.personal.chatloom.wear.ui.components.StayAtTop
import pl.personal.chatloom.wear.ui.components.listPadding
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.components.rememberRowSpec
import pl.personal.chatloom.wear.ui.components.rememberTextInput
import pl.personal.chatloom.wear.ui.components.roundRow
import pl.personal.chatloom.wear.ui.components.rowHeight
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.offline
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type
import pl.personal.chatloom.wear.ui.voice.VoiceFormat

/**
 * Sends at most one message for the life of the screen it belongs to: every
 * way to send closes that screen, so a second tap has nothing left to send.
 * Only a send the watch could not store gives the screen its turn back; the
 * draft stays until then.
 */
@Composable
fun rememberSendOnce(chatId: String, replyTo: String?, onSent: () -> Unit): (String) -> Unit {
    val app = LocalApp.current
    val haptics = LocalHapticFeedback.current
    val sent = remember { AtomicBoolean(false) }
    val here = remember { AtomicBoolean(true) }
    DisposableEffect(Unit) { onDispose { here.set(false) } }
    return remember(chatId, replyTo, onSent) {
        { text ->
            if (sent.compareAndSet(false, true)) {
                app.sendText(
                    chatId, text, replyTo,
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

@Composable
fun ReplyScreen(
    model: ChatViewModel,
    replyTo: String?,
    onSent: () -> Unit,
    onVoice: () -> Unit,
    onEmoji: () -> Unit,
    onActions: () -> Unit,
) {
    val app = LocalApp.current
    val chatId = model.chatId
    val open by model.thread.select { it.value?.chat }
    val quickReplies by app.repository.hello.select { it.quickReplies }
    val offline by app.repository.link.select { it.offline }
    val chat = open ?: app.known[chatId] ?: Chat(chatId)
    val quote by model.thread.select(replyTo) { loaded ->
        loaded.value?.messages?.firstOrNull { it.id == replyTo }?.let { "${if (it.own) "You" else it.sender}: ${it.summary()}" }
    }
    val send = rememberSendOnce(chatId, replyTo, onSent)
    var draft by remember { mutableStateOf(app.draft(chatId)) }
    val write = rememberTextInput("Message") { text ->
        app.setDraft(chatId, text)
        draft = text
    }

    draft?.let { text ->
        ReviewDraft(
            text, chat, quote, offline,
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
    StayAtTop(list, listOf(chat.title, chat.sendVia, quote, offline))
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item(key = "title") { ReplyHeader(chat, quote, offline, roundRow(spec)) }
            item(key = "ways") {
                Row(
                    roundRow(spec).fillMaxWidth().padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                ) {
                    if (VoiceFormat.of(chat.voice) != null) Way(Icons.Filled.Mic, "Voice", "Record a voice message", true, onVoice)
                    Way(Icons.Outlined.Keyboard, "Text", "Dictate or type", VoiceFormat.of(chat.voice) == null, write)
                    Way(Icons.Outlined.EmojiEmotions, "Emoji", "Send an emoji", false, onEmoji)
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

@Composable
private fun ReplyHeader(chat: Chat, quote: String?, offline: Boolean, modifier: Modifier) {
    Column(modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
        // One line, so that the ways to answer stay in view under it; TalkBack hears the whole of it.
        Text(
            if (chat.title.isBlank()) "Reply" else "To ${chat.title}",
            Modifier.padding(horizontal = 16.dp).semantics {
                heading()
                if (chat.title.isNotBlank()) contentDescription = "Reply to ${chat.title}"
            },
            style = Type.Title, color = Ink.Text, maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        SendVia(chat)
        if (offline) Text("Sends when your phone is back", Modifier.padding(top = 2.dp), style = Type.Meta, color = Ink.Warning, textAlign = TextAlign.Center)
        quote?.let {
            Text(
                it,
                Modifier.padding(top = 6.dp).clip(Radius.Card).background(Ink.Selected).padding(horizontal = 12.dp, vertical = 6.dp),
                style = Type.Meta, color = Ink.TextSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/** Only where it is a real question: a person reachable over several networks. */
@Composable
private fun SendVia(chat: Chat) {
    val name = networkName(chat.sendVia)?.takeIf { chat.networks.size > 1 } ?: return
    Row(Modifier.padding(top = 1.dp), verticalAlignment = Alignment.CenterVertically) {
        NetworkGlyph(chat.sendVia!!, 11.dp, color = Ink.TextSecondary, cutout = Ink.Background)
        Spacer(Modifier.width(5.dp))
        Text("via $name", style = Type.Meta, color = Ink.TextSecondary)
    }
}

@Composable
private fun RowScope.Way(icon: ImageVector, label: String, spoken: String, strong: Boolean, onClick: () -> Unit) {
    Column(
        Modifier.weight(1f, fill = false).clip(Radius.Card).clickable(role = Role.Button, onClick = onClick)
            .semantics(mergeDescendants = true) { contentDescription = spoken },
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.size(50.dp).clip(Radius.Pill).background(if (strong) LocalPalette.current.accentFill else Ink.Selected), Alignment.Center) {
            Icon(icon, null, Modifier.size(24.dp), tint = if (strong) Color.White else Ink.Text)
        }
        Text(label, Modifier.padding(top = 3.dp).clearAndSetSemantics { }, style = Type.Meta, color = Ink.TextSecondary, maxLines = 1)
    }
}

/** Dictation mishears; what goes out is what stands here. */
@Composable
private fun ReviewDraft(text: String, chat: Chat, quote: String?, offline: Boolean, onSend: () -> Unit, onRewrite: () -> Unit, onDiscard: () -> Unit) {
    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    StayAtTop(list, listOf(chat.title, chat.sendVia, quote, offline, text))
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item { ReplyHeader(chat, quote, offline, roundRow(spec)) }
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
