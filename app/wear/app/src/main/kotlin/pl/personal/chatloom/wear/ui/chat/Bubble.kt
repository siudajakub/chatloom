// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.HelpOutline
import androidx.compose.material.icons.automirrored.outlined.InsertDriveFile
import androidx.compose.material.icons.automirrored.outlined.StickyNote2
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.BarChart
import androidx.compose.material.icons.outlined.Block
import androidx.compose.material.icons.outlined.BrokenImage
import androidx.compose.material.icons.outlined.Call
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.Place
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Schedule
import androidx.compose.material.icons.outlined.Videocam
import androidx.compose.runtime.Composable
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.Text
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Poll
import pl.personal.chatloom.wear.data.Quote
import pl.personal.chatloom.wear.data.Reaction
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalProbe
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.components.NetworkGlyph
import pl.personal.chatloom.wear.ui.components.Picture
import pl.personal.chatloom.wear.ui.components.Spinner
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.components.rememberPicture
import pl.personal.chatloom.wear.ui.components.step
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type
import pl.personal.chatloom.wear.ui.voice.PlayPhase
import pl.personal.chatloom.wear.ui.voice.Playback
import pl.personal.chatloom.wear.ui.voice.VoiceSpeed

/** 18 dp corners, 4 dp where a bubble joins its group on the sender's side. */
private fun bubbleShape(own: Boolean, joinsAbove: Boolean, joinsBelow: Boolean): Shape {
    val top = if (joinsAbove) Radius.Joined else Radius.Bubble
    val bottom = if (joinsBelow) Radius.Joined else Radius.Bubble
    return if (own) {
        RoundedCornerShape(topStart = Radius.Bubble, topEnd = top, bottomEnd = bottom, bottomStart = Radius.Bubble)
    } else {
        RoundedCornerShape(topStart = top, topEnd = Radius.Bubble, bottomEnd = Radius.Bubble, bottomStart = bottom)
    }
}

/** Slides the element up over the one before it and takes that much less room. */
private fun Modifier.overlapAbove(by: Dp) = layout { measurable, constraints ->
    val placeable = measurable.measure(constraints)
    val lift = by.roundToPx()
    layout(placeable.width, (placeable.height - lift).coerceAtLeast(0)) { placeable.place(0, -lift) }
}

@Composable
fun MessageRow(
    row: TimelineRow.Entry,
    chatId: String,
    onOpenMessage: (String) -> Unit,
    onRetryMessage: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val message = row.message
    LocalProbe.current?.invoke(message.id)
    val onOpen = { onOpenMessage(message.id) }
    when (message.kind) {
        "call" -> return CallRow(message, onOpen, modifier)
        "notice" -> return Text(
            message.text, modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 3.dp), style = Type.Meta,
            color = Ink.TextTertiary, textAlign = androidx.compose.ui.text.style.TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis,
        )
    }
    val maxWidth = LocalConfiguration.current.screenWidthDp.dp * .74f
    Column(
        modifier.fillMaxWidth().padding(top = if (row.joinsAbove) 0.dp else 6.dp),
        horizontalAlignment = if (message.own) Alignment.End else Alignment.Start,
    ) {
        if (row.sender != null || row.network != null) SenderLine(row.sender, row.network)
        message.replyTo?.let { QuotePill(it, message.own, maxWidth) }
        Bubble(row, chatId, maxWidth, onOpen)
        if (message.reactions.isNotEmpty()) Reactions(message.reactions, message.own)
        if (row.showStatus) StatusLine(message, { onRetryMessage(message.id) }, onOpen)
    }
}

@Composable
private fun SenderLine(sender: String?, network: String?) {
    Row(Modifier.padding(start = 12.dp, end = 12.dp, bottom = 2.dp), verticalAlignment = Alignment.CenterVertically) {
        sender?.let {
            Text(it, style = Type.Micro, color = LocalPalette.current.avatar(it).foreground, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        networkName(network)?.let { name ->
            if (sender != null) Spacer(Modifier.width(5.dp))
            NetworkGlyph(network!!, 10.dp, color = Ink.TextTertiary, cutout = Ink.Background)
            Spacer(Modifier.width(4.dp))
            Text(name, style = Type.Micro, color = Ink.TextTertiary, maxLines = 1)
        }
    }
}

/** The quote peeks out from under its answer, as on the phone. */
@Composable
private fun QuotePill(quote: Quote, own: Boolean, maxWidth: Dp) {
    Column(
        Modifier.widthIn(max = maxWidth - 10.dp).clip(RoundedCornerShape(14.dp)).background(Ink.Selected)
            .padding(start = 11.dp, end = 11.dp, top = 6.dp, bottom = 15.dp)
            .semantics(mergeDescendants = true) { contentDescription = "Replying to ${quote.sender}: ${quote.text}" },
    ) {
        if (quote.sender.isNotBlank()) {
            Text(quote.sender, style = Type.Micro, color = Ink.TextSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Text(quote.text, style = Type.Meta, color = Ink.TextSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun Bubble(row: TimelineRow.Entry, chatId: String, maxWidth: Dp, onOpen: () -> Unit) {
    val message = row.message
    val shape = bubbleShape(message.own, row.joinsAbove, row.joinsBelow)
    val lift = if (message.replyTo != null) Modifier.overlapAbove(10.dp) else Modifier
    val open = Modifier.clickable(onClickLabel = "Open message", role = Role.Button, onClick = onOpen)
    // Pictures bring their own surface.
    when (message.kind) {
        "sticker" -> return Box(lift.clip(Radius.Card).then(open)) { StickerContent(message, 92.dp) }
        "image", "video", "round" -> return Column(
            lift.widthIn(max = maxWidth).clip(if (message.kind == "round") Radius.Pill else shape).bubbleFill(message.own).then(open),
        ) { PhotoContent(message, maxWidth) }
    }
    val filled = message.kind != "deleted"
    Box(
        lift.widthIn(min = 40.dp, max = maxWidth).clip(shape)
            .then(if (filled) Modifier.bubbleFill(message.own) else Modifier.border(1.dp, Ink.Border, shape))
            .then(open),
    ) { BubbleContent(message, chatId) }
}

@Composable
private fun Modifier.bubbleFill(own: Boolean): Modifier =
    if (own) background(LocalPalette.current.bubble) else background(Ink.IncomingBubble)

private val Message.ink get() = if (own) Color.White else Ink.Text
private val Message.quietInk get() = if (own) Color.White.copy(alpha = .82f) else Ink.TextSecondary

@Composable
private fun BubbleContent(message: Message, chatId: String) {
    val padding = Modifier.padding(horizontal = 12.dp, vertical = 8.dp)
    when (message.kind) {
        "voice" -> VoiceContent(message, chatId)
        "poll" -> message.poll?.let { PollContent(it, message, padding) } ?: LabelContent(Icons.Outlined.BarChart, message, padding)
        "deleted" -> Row(padding, verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Outlined.Block, null, Modifier.size(14.dp), tint = Ink.TextTertiary)
            Spacer(Modifier.width(6.dp))
            Text(message.text.ifBlank { "Message deleted" }, style = Type.Preview.copy(fontStyle = FontStyle.Italic), color = Ink.TextSecondary)
        }
        "file" -> LabelContent(Icons.AutoMirrored.Outlined.InsertDriveFile, message, padding)
        "location" -> LabelContent(Icons.Outlined.Place, message, padding)
        "other" -> LabelContent(Icons.AutoMirrored.Outlined.StickyNote2, message, padding)
        else -> Column(padding) {
            val loud = message.text.isEmojiOnly()
            Text(
                message.text,
                style = if (loud) Type.Message.copy(fontSize = Type.Message.fontSize * 1.8f, lineHeight = Type.Message.lineHeight * 1.7f) else Type.Message,
                color = message.ink,
                maxLines = 12,
                overflow = TextOverflow.Ellipsis,
            )
            if (message.edited) Text("Edited", style = Type.Micro, color = message.quietInk)
        }
    }
}

@Composable
private fun LabelContent(icon: ImageVector, message: Message, modifier: Modifier) {
    Row(modifier, verticalAlignment = Alignment.CenterVertically) {
        Icon(icon, null, Modifier.size(18.dp), tint = message.quietInk)
        Spacer(Modifier.width(8.dp))
        Text(message.text.ifBlank { "Message" }, style = Type.Preview, color = message.ink, maxLines = 4, overflow = TextOverflow.Ellipsis)
    }
}

/** Play, progress and length; under it what was said, so it can be read without playing. */
@Composable
fun VoiceContent(message: Message, chatId: String, transcriptLines: Int = 3) {
    val app = LocalApp.current
    val haptics = LocalHapticFeedback.current
    val id = message.id
    val phase by app.player.state.select(id) { it.of(id).phase }
    // Read where it is drawn: a moving position must not compose the bubble again.
    val playback = app.player.state.collectAsStateWithLifecycle()
    val progress = remember(playback, id) { derivedStateOf { playback.value.of(id).progress } }
    Column(Modifier.padding(end = 12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            PlayButton(phase, message.media?.playable == true, message.own) {
                app.player.toggle(id) { app.repository.voiceAudio(chatId, id) }
            }
            if (phase == PlayPhase.Playing || phase == PlayPhase.Paused) {
                val speed by app.player.state.select(id) { it.of(id).speed }
                SpeedPill(speed, { progress.value }, message.quietInk, message.ink) {
                    app.player.nextSpeed()
                    haptics.step()
                }
            } else {
                VoiceBars({ progress.value }, message.quietInk, message.ink)
            }
            Spacer(Modifier.width(8.dp))
            VoiceTime(playback, id, message.media?.durationMs ?: 0, message.quietInk)
        }
        val words = message.transcript?.gist ?: message.transcript?.text
        if (!words.isNullOrBlank()) {
            Text(
                words, Modifier.padding(start = 12.dp, bottom = 9.dp), style = Type.Preview, color = message.ink,
                maxLines = transcriptLines, overflow = TextOverflow.Ellipsis,
            )
        } else if (message.transcript?.state == "pending") {
            Text("Transcribing…", Modifier.padding(start = 12.dp, bottom = 9.dp), style = Type.Meta, color = message.quietInk)
        }
    }
}

/** What is left while it plays, the whole length otherwise. */
@Composable
private fun VoiceTime(playback: State<Playback>, id: String, total: Long, color: Color) {
    val text by remember(playback, id, total) {
        derivedStateOf {
            val now = playback.value.of(id)
            Times.duration(if (now.phase == PlayPhase.Playing || now.phase == PlayPhase.Paused) now.leftMs(total) else total)
        }
    }
    Text(text, style = Type.Meta, color = color, maxLines = 1)
}

/** In the place of the bars while the note is open: a tap changes the speed, the fill shows how far it is. */
@Composable
private fun SpeedPill(speed: Float, progress: () -> Float, rest: Color, played: Color, onClick: () -> Unit) {
    val label = VoiceSpeed.label(speed)
    Box(
        Modifier.size(44.dp, 48.dp).clickable(role = Role.Button, onClickLabel = "Change speed", onClick = onClick)
            .semantics { contentDescription = "Speed $label" },
        Alignment.Center,
    ) {
        Box(
            Modifier.fillMaxWidth().height(26.dp).clip(Radius.Pill).drawBehind {
                drawRect(rest.copy(alpha = rest.alpha * .25f))
                drawRect(rest.copy(alpha = rest.alpha * .35f), size = Size(size.width * progress(), size.height))
            },
            Alignment.Center,
        ) {
            // As wide as the bars it replaces, whatever the font size of the watch.
            Text(label, Modifier.clearAndSetSemantics { }, style = TextStyle(fontSize = with(LocalDensity.current) { 13.dp.toSp() }, fontWeight = FontWeight.Medium), color = played, maxLines = 1)
        }
    }
}

/** The sign for "voice", not a waveform: the phone sends none. Fills while it plays. */
@Composable
private fun VoiceBars(progress: () -> Float, rest: Color, played: Color) {
    Box(
        Modifier.size(44.dp, 16.dp).drawBehind {
            val slot = size.width / BarHeights.size
            val width = 2.5.dp.toPx()
            val reached = progress() * BarHeights.size
            BarHeights.forEachIndexed { index, share ->
                val height = size.height * share
                drawRoundRect(
                    if (index < reached) played else rest.copy(alpha = rest.alpha * .55f),
                    Offset(index * slot + (slot - width) / 2, (size.height - height) / 2), Size(width, height), CornerRadius(width / 2),
                )
            }
        },
    )
}

private val BarHeights = floatArrayOf(.35f, .6f, .9f, .55f, 1f, .7f, .4f, .75f, .5f)

@Composable
fun PlayButton(phase: PlayPhase, enabled: Boolean, onAccent: Boolean, onClick: () -> Unit) {
    val label = when (phase) {
        PlayPhase.Playing -> "Pause"
        PlayPhase.Loading -> "Cancel loading"
        else -> "Play voice message"
    }
    Box(
        Modifier.size(48.dp).clip(Radius.Pill).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        val fill = if (onAccent) Color.White.copy(alpha = .22f) else LocalPalette.current.accentFill
        Box(Modifier.size(32.dp).clip(Radius.Pill).background(if (enabled) fill else Ink.Border), Alignment.Center) {
            when (phase) {
                PlayPhase.Loading -> Spinner(Modifier.size(20.dp))
                PlayPhase.Playing -> Icon(Icons.Filled.Pause, null, Modifier.size(20.dp), tint = Color.White)
                else -> Icon(Icons.Filled.PlayArrow, null, Modifier.size(20.dp), tint = if (enabled) Color.White else Ink.TextTertiary)
            }
        }
    }
}

@Composable
fun Track(progress: Float, rest: Color, played: Color, modifier: Modifier = Modifier) {
    Box(
        modifier.height(4.dp).drawBehind {
            val radius = CornerRadius(size.height / 2)
            drawRoundRect(rest.copy(alpha = .4f), cornerRadius = radius)
            if (progress > 0f) drawRoundRect(played, size = Size(size.width * progress, size.height), cornerRadius = radius)
        },
    )
}

@Composable
private fun PollContent(poll: Poll, message: Message, modifier: Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Text(poll.question, style = Type.Label, color = message.ink, maxLines = 3, overflow = TextOverflow.Ellipsis)
        PollBars(poll, message.ink, message.quietInk, limit = 3)
        val left = poll.choices.size - 3
        Text(
            when {
                poll.closed -> "Poll closed"
                left > 0 -> "+$left more · Tap to vote"
                else -> "Tap to vote"
            },
            style = Type.Micro, color = message.quietInk,
        )
    }
}

@Composable
fun PollBars(poll: Poll, ink: Color, quiet: Color, limit: Int) {
    val choices = remember(poll) { poll.choices }
    val total = choices.sumOf { it.votes }.coerceAtLeast(1)
    choices.take(limit).forEach { option ->
        Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { }) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(option.text, Modifier.weight(1f), style = Type.Preview, color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (option.own) Icon(Icons.Outlined.CheckCircle, "Your vote", Modifier.padding(start = 4.dp).size(13.dp), tint = ink)
                Text("${option.votes}", Modifier.padding(start = 5.dp), style = Type.Meta, color = quiet)
            }
            Track(option.votes.toFloat() / total, quiet, ink, Modifier.fillMaxWidth().padding(top = 2.dp))
        }
    }
}

@Composable
private fun PhotoContent(message: Message, maxWidth: Dp) {
    val media = message.media
    val round = message.kind == "round"
    val (width, height) = photoSize(media?.w ?: 0, media?.h ?: 0, round, maxWidth)
    val px = with(LocalDensity.current) { maxOf(width, height).roundToPx() }.coerceAtMost(480)
    val (picture, retry) = rememberPicture(media?.ref, px)
    Box(
        Modifier.size(width, height).background(Ink.Selected).semantics { contentDescription = message.text.ifBlank { "Photo" } },
        contentAlignment = Alignment.Center,
    ) {
        when (picture) {
            is Picture.Ready -> Image(picture.bitmap, null, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
            Picture.Loading -> Unit
            Picture.Failed -> Box(
                Modifier.size(48.dp).clip(Radius.Pill).clickable(enabled = media?.ref != null, onClickLabel = "Load again", onClick = retry),
                Alignment.Center,
            ) { Icon(Icons.Outlined.BrokenImage, "Picture not loaded", Modifier.size(22.dp), tint = Ink.TextTertiary) }
        }
        if (message.kind != "image" && picture != Picture.Failed) {
            Box(Modifier.size(30.dp).clip(Radius.Pill).background(Color.Black.copy(alpha = .55f)), Alignment.Center) {
                Icon(Icons.Outlined.Videocam, null, Modifier.size(17.dp), tint = Color.White)
            }
            if ((media?.durationMs ?: 0) > 0) {
                Text(
                    Times.duration(media!!.durationMs),
                    Modifier.align(Alignment.BottomCenter).padding(bottom = 6.dp).clip(Radius.Pill).background(Color.Black.copy(alpha = .55f)).padding(horizontal = 7.dp, vertical = 1.dp),
                    style = Type.Micro, color = Color.White,
                )
            }
        }
    }
    if (!round) message.caption()?.let {
        Text(it, Modifier.width(width).padding(horizontal = 12.dp, vertical = 7.dp), style = Type.Preview, color = message.ink, maxLines = 4, overflow = TextOverflow.Ellipsis)
    }
}

/** Keeps the shape within what fits between the time and the reply button. */
internal fun photoSize(w: Int, h: Int, round: Boolean, maxWidth: Dp): Pair<Dp, Dp> {
    if (round) return 112.dp to 112.dp
    val ratio = if (w > 0 && h > 0) (w.toFloat() / h).coerceIn(.6f, 1.9f) else 1.3f
    val tallest = 124.dp
    val width = minOf(maxWidth, tallest * ratio)
    return width to width / ratio
}

@Composable
private fun StickerContent(message: Message, side: Dp) {
    val px = with(LocalDensity.current) { side.roundToPx() }
    val (picture, retry) = rememberPicture(message.media?.ref, px)
    Box(Modifier.size(side).semantics { contentDescription = "Sticker" }, contentAlignment = Alignment.Center) {
        when (picture) {
            is Picture.Ready -> Image(picture.bitmap, null, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
            Picture.Loading -> Box(Modifier.fillMaxSize().clip(Radius.Card).background(Ink.Surface))
            Picture.Failed -> Box(
                Modifier.fillMaxSize().clip(Radius.Card).background(Ink.Surface).clickable(message.media?.ref != null, "Load again", onClick = retry),
                Alignment.Center,
            ) { Text("Sticker", style = Type.Meta, color = Ink.TextTertiary) }
        }
    }
}

/** A call is an event between messages, not something somebody said. */
@Composable
private fun CallRow(message: Message, onOpen: () -> Unit, modifier: Modifier) {
    val times = LocalTimes.current
    val missed = !message.own && listOf("missed", "declined", "failed").any { message.text.startsWith(it, ignoreCase = true) }
    Box(modifier.fillMaxWidth().padding(vertical = 5.dp), Alignment.Center) {
        Row(
            Modifier.clip(Radius.Card).background(Ink.Surface).clickable(onClickLabel = "Open message", onClick = onOpen)
                .heightIn(min = 48.dp).padding(start = 8.dp, end = 14.dp, top = 6.dp, bottom = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(Modifier.size(28.dp).clip(Radius.Pill).background(if (missed) Ink.Danger.copy(alpha = .22f) else Ink.Border), Alignment.Center) {
                val video = message.text.contains("video", ignoreCase = true)
                Icon(if (video) Icons.Outlined.Videocam else Icons.Outlined.Call, null, Modifier.size(16.dp), tint = if (missed) Ink.Danger else Ink.Text)
            }
            Spacer(Modifier.width(9.dp))
            Column(Modifier.weight(1f, fill = false)) {
                Text(message.text, style = Type.Preview.copy(fontWeight = FontWeight.Medium), color = Ink.Text, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(times.time(message.ts), style = Type.Micro, color = Ink.TextTertiary)
            }
        }
    }
}

/** Sits on the bubble's lower edge, cut out by a ring of the background. */
@Composable
private fun Reactions(reactions: List<Reaction>, own: Boolean) {
    val spoken = reactions.joinToString { "${it.count} ${it.key}" + if (it.own) ", yours" else "" }
    Row(
        Modifier.overlapAbove(6.dp).padding(horizontal = 10.dp).semantics(mergeDescendants = true) { contentDescription = "Reactions: $spoken" },
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        reactions.take(3).forEach { reaction ->
            Row(
                Modifier.clip(Radius.Pill).background(Ink.Background).padding(1.5.dp).clip(Radius.Pill)
                    .background(if (reaction.own) LocalPalette.current.accentTint else Ink.Border)
                    .padding(horizontal = 6.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(reaction.key, style = Type.Meta, maxLines = 1)
                if (reaction.count > 1) Text("${reaction.count}", Modifier.padding(start = 3.dp), style = Type.Micro, color = Ink.Text)
            }
        }
        if (reactions.size > 3) {
            Text(
                "+${reactions.size - 3}",
                Modifier.clip(Radius.Pill).background(Ink.Border).padding(horizontal = 6.dp, vertical = 3.dp),
                style = Type.Micro, color = Ink.TextSecondary,
            )
        }
    }
}

@Composable
private fun StatusLine(message: Message, onRetry: () -> Unit, onOpen: () -> Unit) {
    when (message.status) {
        "failed", "unconfirmed" -> {
            val failed = message.status == "failed"
            // What the network can never take is explained on the message's own screen, not tried again.
            val again = message.canRetry
            Row(
                Modifier.heightIn(min = 48.dp).clip(Radius.Pill)
                    .clickable(onClickLabel = if (again) "Try again" else "Open message", role = Role.Button, onClick = if (again) onRetry else onOpen)
                    .padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                val tint = if (failed) Ink.Danger else Ink.Warning
                Icon(if (failed) Icons.Outlined.ErrorOutline else Icons.AutoMirrored.Outlined.HelpOutline, null, Modifier.size(16.dp), tint = tint)
                Spacer(Modifier.width(6.dp))
                Column {
                    Text(if (failed) "Not sent" else "May not be sent", style = Type.Meta.copy(fontWeight = FontWeight.Medium), color = Ink.Text)
                    Text(if (again) "Tap to try again" else "Not on this network", style = Type.Micro, color = Ink.TextSecondary)
                }
                if (again) {
                    Spacer(Modifier.width(8.dp))
                    Icon(Icons.Outlined.Refresh, null, Modifier.size(18.dp), tint = Ink.Text)
                }
            }
        }
        // Neither trouble nor a job for the user, so it stays as quiet as "Sent".
        "waiting" -> Row(Modifier.padding(horizontal = 12.dp, vertical = 3.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.Outlined.Schedule, null, Modifier.size(12.dp), tint = Ink.TextSecondary)
            Spacer(Modifier.width(4.dp))
            Text(WaitingForPhone, style = Type.Micro, color = Ink.TextSecondary, maxLines = 1)
        }
        else -> Text(
            when (message.status) {
                "sending" -> "Sending…"
                "read" -> "Read"
                else -> "Sent"
            },
            Modifier.padding(horizontal = 12.dp, vertical = 2.dp),
            style = Type.Micro, color = Ink.TextTertiary,
        )
    }
}

const val WaitingForPhone = "Waiting for phone"

/** Up to three emoji and nothing else are shown large, as on the phone. */
internal fun String.isEmojiOnly(): Boolean {
    val text = trim()
    if (text.isEmpty() || text.length > 24) return false
    var count = 0
    var joined = false
    var i = 0
    while (i < text.length) {
        val code = text.codePointAt(i)
        i += Character.charCount(code)
        when {
            code == 0x200D -> joined = true
            code == 0xFE0F || code in 0x1F3FB..0x1F3FF -> Unit
            code in 0x1F1E6..0x1F1FF -> { if (!joined) count++; joined = !joined }
            code >= 0x1F000 || code in 0x2600..0x27BF || code in 0x2B00..0x2BFF || code == 0x2764 -> {
                if (!joined) count++
                joined = false
            }
            Character.isWhitespace(code) -> Unit
            else -> return false
        }
    }
    return count in 1..3
}
