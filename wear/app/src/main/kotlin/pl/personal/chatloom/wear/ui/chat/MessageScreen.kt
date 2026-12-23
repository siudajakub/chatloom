// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.gestures.ScrollableState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.material.icons.outlined.AddReaction
import androidx.compose.material.icons.outlined.BrokenImage
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.HowToVote
import androidx.compose.material.icons.outlined.RadioButtonUnchecked
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Smartphone
import androidx.compose.material.icons.outlined.Subtitles
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.foundation.requestFocusOnHierarchyActive
import androidx.wear.compose.foundation.rotary.RotaryScrollableDefaults
import androidx.wear.compose.foundation.rotary.rotaryScrollable
import androidx.wear.compose.material3.AlertDialog
import androidx.wear.compose.material3.AlertDialogDefaults
import androidx.wear.compose.material3.CircularProgressIndicator
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.rememberTransformationSpec
import androidx.wear.compose.material3.lazy.transformedHeight
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.PendingSend
import pl.personal.chatloom.wear.data.Poll
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.Picture
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.components.rememberPicture
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.reply.EmojiButton
import pl.personal.chatloom.wear.ui.state.Blocked
import pl.personal.chatloom.wear.ui.state.BlockedScreen
import pl.personal.chatloom.wear.ui.state.blocked
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

/** Reacting with the emoji already given takes it back. Compared as on the phone, without variation selectors. */
fun AppViewModel.toggleReaction(chatId: String, message: Message, key: String, onOk: () -> Unit = {}) {
    val mine = message.reactions.firstOrNull { it.own && sameEmoji(it.key, key) }
    act("react:${message.id}", if (mine == null) "Couldn't react" else "Couldn't remove", onOk) {
        react(chatId, message.id, mine?.key ?: key, remove = mine != null)
    }
}

internal fun sameEmoji(a: String, b: String) = a.replace("\uFE0F", "") == b.replace("\uFE0F", "")

@Composable
fun MessageScreen(
    model: ChatViewModel,
    messageId: String,
    onReply: () -> Unit,
    onImage: (String) -> Unit,
    onMoreReactions: () -> Unit,
    onGone: () -> Unit,
) {
    val app = LocalApp.current
    val loaded by model.thread.collectAsStateWithLifecycle()
    val hello by app.repository.hello.collectAsStateWithLifecycle()
    // Kept, so a message that scrolls out of the loaded window does not vanish while it is read.
    var kept by remember { mutableStateOf<Message?>(null) }
    if (loaded.value == null) kept = null
    // A pending message goes on under the phone's id once it is sent.
    val found = loaded.value?.messages?.firstOrNull { it.id == messageId || messageId == PendingSend.LOCAL_PREFIX + it.actionId }
    val gone = found == null && kept?.id?.startsWith(PendingSend.LOCAL_PREFIX) == true
    LaunchedEffect(gone) { if (gone) onGone() }
    // Deleted on the phone before it was sent: there is nothing left to show or to retry.
    if (gone) return
    val message = found ?: kept
    if (message == null) {
        val link by app.repository.link.collectAsStateWithLifecycle()
        when (val block = blocked(loaded, link, hello.hidden)) {
            null -> BlockedScreen(Blocked.NotFound) {}
            Blocked.Loading -> LoadingChat(null)
            else -> BlockedScreen(block, onRetry = model::retryLoad)
        }
        return
    }
    if (kept != message) kept = message

    val chatId = model.chatId
    val times = LocalTimes.current
    val list = rememberTransformingLazyColumnState()
    val spec = rememberTransformationSpec()
    val haptics = LocalHapticFeedback.current
    val reactions = (loaded.value?.reactions?.ifEmpty { null } ?: hello.reactions)
    val canSend = loaded.value?.chat?.canSend == true

    ScreenScaffold(list) { padding ->
        TransformingLazyColumn(Modifier.fillMaxSize(), list, padding, verticalArrangement = Arrangement.spacedBy(6.dp)) {
            item(key = "head") {
                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(
                        if (message.own) "You" else message.sender, style = Type.Title, color = Ink.Text, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center,
                    )
                    val merged = (loaded.value?.chat?.networks?.size ?: 0) > 1
                    Text(
                        listOfNotNull(times.separator(message.ts, LocalNow.current), networkName(message.network).takeIf { merged }, "Edited".takeIf { message.edited })
                            .joinToString(" · "),
                        style = Type.Meta, color = Ink.TextTertiary, textAlign = TextAlign.Center,
                    )
                }
            }
            item(key = "body") { MessageBody(message, chatId, onImage) }
            if (message.poll != null) {
                item(key = "vote") { PollVote(message.poll, "$chatId/${message.id}") { ids, done -> app.act("vote:${message.id}", "Couldn't vote", done) { vote(chatId, message.id, ids) } } }
            }
            message.transcript?.let { transcript ->
                if (transcript.canRequest) {
                    item(key = "transcribe") {
                        var asked by remember { mutableStateOf(false) }
                        ActionButton(
                            if (asked) "Transcribing…" else "Transcribe",
                            {
                                asked = true
                                app.act("transcribe:${message.id}", "Couldn't transcribe") {
                                    transcribe(chatId, message.id).also { if (it is Outcome.Failed) asked = false }
                                }
                            },
                            Modifier.transformedHeight(this, spec), icon = Icons.Outlined.Subtitles,
                            secondary = "This may take a while", enabled = !asked, transformation = SurfaceTransformation(spec),
                        )
                    }
                }
            }
            if (message.canReact && reactions.isNotEmpty()) {
                item(key = "react") { ReactionBar(reactions, message, { app.toggleReaction(chatId, message, it) }, onMoreReactions) }
            }
            if (message.own && message.status in setOf("failed", "unconfirmed")) {
                item(key = "retry") {
                    var asked by remember(message.status) { mutableStateOf(false) }
                    ActionButton(
                        "Try again",
                        {
                            asked = true
                            haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                            app.repository.retry(chatId, message.id)
                        },
                        Modifier.transformedHeight(this, spec), icon = Icons.Outlined.Refresh, enabled = !asked, filled = true,
                        secondary = if (message.status == "failed") "Not sent" else "Never sends it twice", transformation = SurfaceTransformation(spec),
                    )
                }
            }
            if (message.canReply && canSend) {
                item(key = "reply") {
                    ActionButton("Reply", onReply, Modifier.transformedHeight(this, spec), icon = Icons.AutoMirrored.Outlined.Reply, transformation = SurfaceTransformation(spec))
                }
            }
            item(key = "phone") {
                ActionButton(
                    "Open on phone",
                    { app.act("open", "Couldn't open", { app.say("Check your phone") }) { openOnPhone(chatId) } },
                    Modifier.transformedHeight(this, spec), icon = Icons.Outlined.Smartphone, transformation = SurfaceTransformation(spec),
                )
            }
        }
    }
}

@Composable
private fun MessageBody(message: Message, chatId: String, onImage: (String) -> Unit) {
    when (message.kind) {
        "voice" -> Column(Modifier.fillMaxWidth()) {
            Box(Modifier.align(Alignment.CenterHorizontally).clip(Radius.Card).background(Ink.IncomingBubble)) {
                VoiceContent(message.copy(own = false, transcript = null), chatId)
            }
            val transcript = message.transcript
            val text = transcript?.text ?: transcript?.gist
            if (!text.isNullOrBlank()) {
                transcript?.gist?.takeIf { it != text }?.let {
                    Text(it, Modifier.padding(start = 8.dp, end = 8.dp, top = 8.dp), style = Type.Label, color = Ink.Text)
                }
                Text(text, Modifier.padding(horizontal = 8.dp, vertical = 6.dp), style = Type.Message, color = Ink.Text)
            } else if (transcript?.state == "pending") {
                Text("Transcribing…", Modifier.align(Alignment.CenterHorizontally).padding(top = 6.dp), style = Type.Meta, color = Ink.TextSecondary)
            } else if (transcript?.state == "failed") {
                Text("No transcript", Modifier.align(Alignment.CenterHorizontally).padding(top = 6.dp), style = Type.Meta, color = Ink.TextTertiary)
            }
        }
        "image", "video", "round", "sticker" -> Column(horizontalAlignment = Alignment.CenterHorizontally) {
            val media = message.media
            val side = (LocalConfiguration.current.screenWidthDp * .72f).dp
            val (picture, retry) = rememberPicture(media?.ref, 480)
            val shape = if (message.kind == "round") Radius.Pill else Radius.Card
            val zoom = message.kind == "image" && media?.ref != null
            Box(
                Modifier.width(side).aspectRatio(if (media != null && media.w > 0 && media.h > 0) (media.w.toFloat() / media.h).coerceIn(.6f, 2f) else 1f)
                    .clip(shape).background(Ink.Surface)
                    .clickable(enabled = zoom || picture == Picture.Failed, onClickLabel = if (picture == Picture.Failed) "Load again" else "View full screen") {
                        if (picture == Picture.Failed) retry() else onImage(media!!.ref!!)
                    }.semantics { contentDescription = message.text.ifBlank { "Photo" } },
                Alignment.Center,
            ) {
                when (picture) {
                    is Picture.Ready -> Image(picture.bitmap, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                    Picture.Loading -> CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
                    Picture.Failed -> Icon(Icons.Outlined.BrokenImage, null, Modifier.size(24.dp), tint = Ink.TextTertiary)
                }
            }
            if (message.kind == "video" || message.kind == "round") {
                Text("Videos play on your phone", Modifier.padding(top = 6.dp), style = Type.Meta, color = Ink.TextSecondary)
            }
            if (message.kind != "sticker") message.caption()?.let { FullText(it) }
        }
        "poll" -> message.poll ?: FullText(message.text)
        else -> Column {
            FullText(message.text)
            if (message.truncated) Text("The rest is on your phone", Modifier.fillMaxWidth(), style = Type.Meta, color = Ink.TextSecondary, textAlign = TextAlign.Center)
        }
    }
}

@Composable
private fun FullText(text: String) {
    // Short text sits in the middle of the round screen; long text needs a steady left edge.
    val short = text.length < 60 && '\n' !in text
    Text(
        text, Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp), style = Type.Message, color = Ink.Text,
        textAlign = if (short) TextAlign.Center else TextAlign.Start,
    )
}

@Composable
private fun ReactionBar(reactions: List<String>, message: Message, onToggle: (String) -> Unit, onMore: () -> Unit) {
    val mine = message.reactions.filter { it.own }.map { it.key }
    // Three fit beside "more" at 198 dp with full-size targets; an own reaction is always among them.
    val shown = (mine + reactions).distinctBy { it.replace("\uFE0F", "") }
    val room = if (LocalConfiguration.current.screenWidthDp >= 220) 4 else 3
    val first = if (shown.size > room) shown.take(room - 1) else shown
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        first.forEach { key -> EmojiButton(key, mine.any { sameEmoji(it, key) }) { onToggle(key) } }
        if (shown.size > first.size) {
            Box(
                Modifier.size(48.dp).clip(Radius.Pill).background(Ink.Surface).clickable(role = Role.Button, onClick = onMore)
                    .semantics { contentDescription = "More reactions" },
                Alignment.Center,
            ) { Icon(Icons.Outlined.AddReaction, null, Modifier.size(22.dp), tint = Ink.TextSecondary) }
        }
    }
}

/** Choosing is free; only the confirmed button votes. */
@Composable
internal fun PollVote(poll: Poll, key: String, onVote: (List<String>, done: () -> Unit) -> Unit) {
    val mine = poll.options.filter { it.own }.map { it.id }
    var chosen by rememberSaveable(key, mine) { mutableStateOf(mine) }
    var confirming by remember { mutableStateOf(false) }
    val votes = poll.options.sumOf { it.votes }.coerceAtLeast(1)
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(poll.question, Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), style = Type.Label, color = Ink.Text, textAlign = TextAlign.Center)
        poll.options.forEach { option ->
            val on = option.id in chosen
            Column(
                Modifier.fillMaxWidth().heightIn(min = 48.dp).clip(Radius.Row).background(if (on) LocalPalette.current.accentTint else Ink.Surface)
                    .clickable(enabled = !poll.closed) {
                        chosen = when {
                            !poll.multi -> listOf(option.id)
                            on -> chosen - option.id
                            else -> chosen + option.id
                        }
                    }
                    .semantics(mergeDescendants = true) { selected = on; role = if (poll.multi) Role.Checkbox else Role.RadioButton }
                    .padding(horizontal = 14.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.Center,
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (!poll.closed || option.own) {
                        Icon(
                            if (on) Icons.Outlined.CheckCircle else Icons.Outlined.RadioButtonUnchecked, null, Modifier.size(18.dp),
                            tint = if (on) LocalPalette.current.accent else Ink.TextTertiary,
                        )
                        Spacer(Modifier.width(8.dp))
                    }
                    Text(option.text, Modifier.weight(1f), style = Type.Label, color = Ink.Text, maxLines = 3, overflow = TextOverflow.Ellipsis)
                    Text("${option.votes}", Modifier.padding(start = 6.dp).semantics { contentDescription = "${option.votes} votes" }, style = Type.Meta, color = Ink.TextSecondary)
                }
                Track(option.votes.toFloat() / votes, Ink.TextTertiary, LocalPalette.current.accent, Modifier.fillMaxWidth().padding(top = 5.dp))
            }
        }
        if (poll.closed) {
            Text("Poll closed", Modifier.fillMaxWidth().padding(4.dp), style = Type.Meta, color = Ink.TextSecondary, textAlign = TextAlign.Center)
        } else {
            val changed = chosen.toSet() != mine.toSet()
            ActionButton("Vote", { confirming = true }, icon = Icons.Outlined.HowToVote, filled = changed, enabled = changed && (chosen.isNotEmpty() || mine.isNotEmpty()))
        }
    }
    val names = poll.options.filter { it.id in chosen }.joinToString { it.text }
    AlertDialog(
        visible = confirming,
        onDismissRequest = { confirming = false },
        title = { Text(if (names.isEmpty()) "Remove your vote?" else "Vote for $names?", style = Type.Title, textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis) },
        confirmButton = {
            AlertDialogDefaults.ConfirmButton({
                if (confirming) {
                    confirming = false
                    onVote(chosen) {}
                }
            })
        },
    )
}

/** Fits the round screen first; the bezel zooms, a finger moves, a double tap goes back and forth. */
@Composable
fun ImageScreen(ref: String) {
    val (picture, retry) = rememberPicture(ref, 480)
    var zoom by remember { mutableFloatStateOf(1f) }
    var pan by remember { mutableStateOf(Offset.Zero) }
    var size by remember { mutableStateOf(IntSize.Zero) }
    fun apply(nextZoom: Float, move: Offset) {
        zoom = nextZoom.coerceIn(1f, MaxZoom)
        val limit = Offset(size.width * (zoom - 1) / 2, size.height * (zoom - 1) / 2)
        pan = Offset((pan.x + move.x).coerceIn(-limit.x, limit.x), (pan.y + move.y).coerceIn(-limit.y, limit.y))
    }
    val focus = remember { FocusRequester() }
    val bezel = remember {
        ScrollableState { delta ->
            val before = zoom
            apply(zoom * (1 + delta / 500f), Offset.Zero)
            if (zoom == before) 0f else delta
        }
    }
    ScreenScaffold(timeText = {}) {
        Box(
            Modifier.fillMaxSize().clipToBounds()
                .requestFocusOnHierarchyActive()
                .rotaryScrollable(RotaryScrollableDefaults.behavior(bezel, flingBehavior = null, hapticFeedbackEnabled = false), focus)
                .onSizeChanged { size = it }
                .pointerInput(Unit) {
                    detectTapGestures(onDoubleTap = { if (zoom > 1f) { zoom = 1f; pan = Offset.Zero } else apply(2.5f, Offset.Zero) })
                }
                // Unzoomed, a drag must stay a swipe to dismiss.
                .then(if (zoom > 1f) Modifier.pointerInput(Unit) { detectTransformGestures { _, move, pinch, _ -> apply(zoom * pinch, move) } } else Modifier)
                .semantics { contentDescription = "Photo" },
            Alignment.Center,
        ) {
            when (picture) {
                is Picture.Ready -> Image(
                    picture.bitmap, null,
                    Modifier.fillMaxSize().graphicsLayer {
                        scaleX = zoom
                        scaleY = zoom
                        translationX = pan.x
                        translationY = pan.y
                    },
                    contentScale = ContentScale.Fit,
                )
                Picture.Loading -> Column(verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    CircularProgressIndicator(Modifier.size(32.dp))
                    if (rememberSlow(true)) Text(WakingPhone, style = Type.Preview, color = Ink.TextSecondary)
                }
                Picture.Failed -> ActionButton("Load again", retry, Modifier.padding(horizontal = 24.dp), icon = Icons.Outlined.Refresh)
            }
        }
    }
}

private const val MaxZoom = 5f
