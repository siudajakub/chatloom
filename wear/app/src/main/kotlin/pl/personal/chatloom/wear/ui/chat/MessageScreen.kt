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
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.RadioButtonUnchecked
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Smartphone
import androidx.compose.material.icons.outlined.Subtitles
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.derivedStateOf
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
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnScope
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.foundation.requestFocusOnHierarchyActive
import androidx.wear.compose.foundation.rotary.RotaryScrollableDefaults
import androidx.wear.compose.foundation.rotary.rotaryScrollable
import androidx.wear.compose.material3.AlertDialog
import androidx.wear.compose.material3.AlertDialogDefaults
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.TransformationSpec
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.PendingSend
import pl.personal.chatloom.wear.data.Poll
import pl.personal.chatloom.wear.data.PollOption
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.TimedText
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.Picture
import pl.personal.chatloom.wear.ui.components.RoundText
import pl.personal.chatloom.wear.ui.components.Spinner
import pl.personal.chatloom.wear.ui.components.StayAtTop
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.listPadding
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.components.rememberPicture
import pl.personal.chatloom.wear.ui.components.rememberRowSpec
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.components.roundRow
import pl.personal.chatloom.wear.ui.components.rowHeight
import pl.personal.chatloom.wear.ui.reply.EmojiButton
import pl.personal.chatloom.wear.ui.components.step
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.Blocked
import pl.personal.chatloom.wear.ui.state.BlockedScreen
import pl.personal.chatloom.wear.ui.state.blocked
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type
import pl.personal.chatloom.wear.ui.voice.VolumeBar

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
    onWrite: (replyTo: String) -> Unit,
    onGone: () -> Unit,
) {
    val app = LocalApp.current
    val loaded by model.thread.collectAsStateWithLifecycle()
    val hidden by app.repository.hello.select { it.hidden }
    val usual by app.repository.hello.select { it.reactions }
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
        when (val block = blocked(loaded, link, hidden)) {
            null -> BlockedScreen(Blocked.NotFound) {}
            Blocked.Loading -> LoadingChat(null)
            else -> BlockedScreen(block, onRetry = model::retryLoad)
        }
        return
    }
    if (kept != message) kept = message

    val chatId = model.chatId
    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    val haptics = LocalHapticFeedback.current
    val reactions = loaded.value?.reactions?.ifEmpty { null } ?: usual
    val canSend = loaded.value?.chat?.canSend == true
    val merged = (loaded.value?.chat?.networks?.size ?: 0) > 1
    val failed = message.own && message.status == "failed"
    val again = message.own && message.status in setOf("failed", "unconfirmed") && message.canRetry
    val ballot = message.poll?.let { rememberBallot(it, "$chatId/${message.id}") }

    // A transcript that arrives, or an update of the status, must not carry the reader away from the start.
    StayAtTop(list, message.transcript to message.status)
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            item(key = "head") {
                Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(
                        if (message.own) "You" else message.sender, style = Type.Title, color = Ink.Text, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center,
                    )
                    val facts = listOfNotNull(networkName(message.network).takeIf { merged }, "Edited".takeIf { message.edited })
                    // The time of a failed message stands on its button, which then fits on the first screen.
                    if (!failed || !again) TimedText(Type.Meta, Ink.TextTertiary, textAlign = TextAlign.Center, key = message.ts to facts) { now ->
                        (listOf(separator(message.ts, now)) + facts).joinToString(" · ")
                    }
                }
            }
            messageBody(message, chatId, spec, onImage)
            if (message.pending) note("status", if (message.status == "waiting") "$WaitingForPhone. It sends by itself." else "Sending…", spec)
            // What did not go out comes first: nobody can answer or react to it yet.
            if (again) {
                item(key = "retry") {
                    val times = LocalTimes.current
                    val now = LocalNow.current
                    val sentAt by remember(times, now, message.ts) { derivedStateOf { times.separator(message.ts, now.value) } }
                    ActionButton(
                        "Try again",
                        { if (app.retry(chatId, message.id)) haptics.performHapticFeedback(HapticFeedbackType.Confirm) },
                        rowHeight(spec), icon = Icons.Outlined.Refresh, filled = true,
                        secondary = if (failed) "Not sent · $sentAt" else "Never sends it twice", transformation = SurfaceTransformation(spec),
                    )
                }
            }
            if (failed && !again) {
                note("refused", if (message.kind == "voice") "Not sent. This network doesn't take voice messages." else "Not sent. This network doesn't take it.", spec)
                // Only its exact message leads to the same network; a text that looks the same may not.
                val original = message.replyToId
                if (canSend && original != null) {
                    item(key = "write") {
                        ActionButton("Reply with text", { onWrite(original) }, rowHeight(spec), icon = Icons.Outlined.Keyboard, filled = true, transformation = SurfaceTransformation(spec))
                    }
                }
            }
            if (message.poll != null && ballot != null) pollItems(message.poll, ballot, spec)
            if (message.transcript?.canRequest == true) {
                item(key = "transcribe") {
                    var asked by remember { mutableStateOf(false) }
                    ActionButton(
                        if (asked) "Transcribing…" else "Transcribe",
                        {
                            app.act("transcribe:${message.id}", "Couldn't transcribe", onFailed = { asked = false }) {
                                asked = true
                                transcribe(chatId, message.id)
                            }
                        },
                        rowHeight(spec), icon = Icons.Outlined.Subtitles,
                        secondary = "This may take a while", enabled = !asked, transformation = SurfaceTransformation(spec),
                    )
                }
            }
            if (message.canReact && !message.unsent && reactions.isNotEmpty()) {
                item(key = "react") { ReactionBar(reactions, message, roundRow(spec), { haptics.step(); app.toggleReaction(chatId, message, it) }, onMoreReactions) }
            }
            if (message.canReply && canSend && !message.unsent) {
                item(key = "reply") {
                    ActionButton("Reply", onReply, rowHeight(spec), icon = Icons.AutoMirrored.Outlined.Reply, transformation = SurfaceTransformation(spec))
                }
            }
            item(key = "phone") {
                ActionButton(
                    "Open on phone",
                    { app.act("open", "Couldn't open", { app.say("Check your phone") }) { openOnPhone(chatId) } },
                    rowHeight(spec), icon = Icons.Outlined.Smartphone, transformation = SurfaceTransformation(spec),
                )
            }
        }
        val volume by app.player.volume.collectAsStateWithLifecycle()
        volume?.let { VolumeBar(it, Modifier.align(Alignment.BottomCenter)) }
    }
    if (message.poll != null && ballot != null) {
        ConfirmVote(message.poll, ballot) { ids -> app.act("vote:${message.id}", "Couldn't vote") { vote(chatId, message.id, ids) } }
    }
}

/** Several rows, so that each of them can follow the round edge on its own. */
private fun TransformingLazyColumnScope.messageBody(message: Message, chatId: String, spec: TransformationSpec, onImage: (String) -> Unit) {
    when (message.kind) {
        "voice" -> {
            item(key = "body") {
                val bare = remember(message) { message.copy(own = false, transcript = null) }
                Box(roundRow(spec).clip(Radius.Card).background(Ink.IncomingBubble)) { VoiceContent(bare, chatId) }
            }
            val transcript = message.transcript
            val text = transcript?.text ?: transcript?.gist
            when {
                !text.isNullOrBlank() -> {
                    transcript?.gist?.takeIf { it != text }?.let { gist ->
                        item(key = "gist") { RoundText(gist, Modifier.fillMaxWidth().padding(horizontal = 8.dp), Type.Label, Ink.Text) }
                    }
                    item(key = "words") { RoundText(text, Modifier.fillMaxWidth().padding(horizontal = 8.dp), Type.Message, Ink.Text) }
                }
                transcript?.state == "pending" -> note("words", "Transcribing…", spec)
                transcript?.state == "failed" -> note("words", "No transcript", spec)
            }
        }
        "image", "video", "round", "sticker" -> {
            item(key = "body") { MessagePicture(message, roundRow(spec), onImage) }
            if (message.kind == "video" || message.kind == "round") note("where", "Videos play on your phone", spec)
            if (message.kind != "sticker") message.caption()?.let { caption -> item(key = "words") { FullText(caption) } }
        }
        else -> {
            if (message.poll == null) item(key = "body") { FullText(message.text) }
            if (message.truncated) note("where", "The rest is on your phone", spec)
        }
    }
}

private fun TransformingLazyColumnScope.note(key: String, text: String, spec: TransformationSpec) {
    item(key = key) { Text(text, roundRow(spec), style = Type.Meta, color = Ink.TextSecondary, textAlign = TextAlign.Center) }
}

@Composable
private fun MessagePicture(message: Message, modifier: Modifier, onImage: (String) -> Unit) {
    val media = message.media
    val side = (LocalConfiguration.current.screenWidthDp * .72f).dp
    // Large enough for the full screen, which then opens without another load.
    val (picture, retry) = rememberPicture(media?.ref, 480)
    val shape = if (message.kind == "round") Radius.Pill else Radius.Card
    val zoom = message.kind == "image" && media?.ref != null
    Box(
        modifier.width(side).aspectRatio(if (media != null && media.w > 0 && media.h > 0) (media.w.toFloat() / media.h).coerceIn(.6f, 2f) else 1f)
            .clip(shape).background(Ink.Surface)
            .clickable(enabled = zoom || picture == Picture.Failed, onClickLabel = if (picture == Picture.Failed) "Load again" else "View full screen") {
                if (picture == Picture.Failed) retry() else onImage(media!!.ref!!)
            }.semantics { contentDescription = message.text.ifBlank { "Photo" } },
        Alignment.Center,
    ) {
        when (picture) {
            is Picture.Ready -> Image(picture.bitmap, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
            Picture.Loading -> Spinner(Modifier.size(24.dp))
            Picture.Failed -> Icon(Icons.Outlined.BrokenImage, null, Modifier.size(24.dp), tint = Ink.TextTertiary)
        }
    }
}

@Composable
private fun FullText(text: String) {
    // Short text sits in the middle of the round screen; long text needs a steady left edge.
    val short = text.length < 60 && '\n' !in text
    RoundText(
        text, Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), Type.Message, Ink.Text,
        if (short) TextAlign.Center else TextAlign.Start,
    )
}

@Composable
private fun ReactionBar(reactions: List<String>, message: Message, modifier: Modifier, onToggle: (String) -> Unit, onMore: () -> Unit) {
    val mine = message.reactions.filter { it.own }.map { it.key }
    // Three fit beside "more" at 198 dp with full-size targets; an own reaction is always among them.
    val shown = (mine + reactions).distinctBy { it.replace("\uFE0F", "") }
    val room = if (LocalConfiguration.current.screenWidthDp >= 220) 4 else 3
    val first = if (shown.size > room) shown.take(room - 1) else shown
    Row(modifier, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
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
private class Ballot(val mine: List<String>, chosen: MutableState<List<String>>) {
    var chosen by chosen
    var confirming by mutableStateOf(false)
    val changed get() = chosen.toSet() != mine.toSet()
}

@Composable
private fun rememberBallot(poll: Poll, key: String): Ballot {
    val mine = remember(poll) { poll.choices.filter { it.own }.map { it.id } }
    val chosen = rememberSaveable(key, mine) { mutableStateOf(mine) }
    return remember(chosen, mine) { Ballot(mine, chosen) }
}

private fun TransformingLazyColumnScope.pollItems(poll: Poll, ballot: Ballot, spec: TransformationSpec) {
    val choices = poll.choices
    val votes = choices.sumOf { it.votes }.coerceAtLeast(1)
    item(key = "question") {
        Text(poll.question, roundRow(spec).fillMaxWidth().padding(horizontal = 8.dp, vertical = 2.dp), style = Type.Label, color = Ink.Text, textAlign = TextAlign.Center)
    }
    items(choices.size, key = { "option:${choices[it].id}" }) { PollChoice(poll, choices[it], votes, ballot, roundRow(spec)) }
    if (poll.closed) {
        note("closed", "Poll closed", spec)
    } else {
        item(key = "vote") {
            ActionButton(
                "Vote", { ballot.confirming = true }, rowHeight(spec), icon = Icons.Outlined.HowToVote,
                filled = ballot.changed, enabled = ballot.changed, transformation = SurfaceTransformation(spec),
            )
        }
    }
}

@Composable
private fun PollChoice(poll: Poll, option: PollOption, votes: Int, ballot: Ballot, modifier: Modifier) {
    val on = option.id in ballot.chosen
    Column(
        modifier.fillMaxWidth().heightIn(min = 48.dp).clip(Radius.Row).background(if (on) LocalPalette.current.accentTint else Ink.Surface)
            .clickable(enabled = !poll.closed) {
                ballot.chosen = when {
                    !poll.multi -> listOf(option.id)
                    on -> ballot.chosen - option.id
                    else -> ballot.chosen + option.id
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

@Composable
private fun ConfirmVote(poll: Poll, ballot: Ballot, onVote: (List<String>) -> Unit) {
    val names = poll.choices.filter { it.id in ballot.chosen }.joinToString { it.text }
    AlertDialog(
        visible = ballot.confirming,
        onDismissRequest = { ballot.confirming = false },
        title = { Text(if (names.isEmpty()) "Remove your vote?" else "Vote for $names?", style = Type.Title, textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis) },
        confirmButton = {
            AlertDialogDefaults.ConfirmButton({
                if (ballot.confirming) {
                    ballot.confirming = false
                    onVote(ballot.chosen)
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
                    Spinner(Modifier.size(32.dp), 3.dp)
                    if (rememberSlow(true)) Text(WakingPhone, style = Type.Preview, color = Ink.TextSecondary)
                }
                Picture.Failed -> ActionButton("Load again", retry, Modifier.padding(horizontal = 24.dp), icon = Icons.Outlined.Refresh)
            }
        }
    }
}

private const val MaxZoom = 5f
