// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.outlined.Reply
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.MicOff
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewModelScope
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.Text
import java.io.File
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Recording
import pl.personal.chatloom.wear.data.VoiceAudio
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.chat.Target
import pl.personal.chatloom.wear.ui.components.LocalAmbient
import pl.personal.chatloom.wear.ui.components.NetworkGlyph
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.StateAction
import pl.personal.chatloom.wear.ui.state.StateScreen
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

class VoiceViewModel(app: AppViewModel, private val saved: SavedStateHandle) : ViewModel() {
    private val services = app.services

    /**
     * Where the recording goes: what the screen said when the user started it. The chat may
     * choose another network since then, but the file has the format of this one.
     * Saved without the quote, which is content and comes from the conversation anyway.
     */
    var aimed by mutableStateOf<Target?>(
        saved.get<ArrayList<String?>>("aim")?.let { (network, route, voice) -> Target(null, network, route, voice?.let(VoiceFormat::valueOf)) },
    )
        private set

    fun aim(at: Target) {
        aimed = at.copy(quote = null)
        saved["aim"] = arrayListOf(at.network, at.route, at.voice?.name)
    }

    val recorder = RecorderController(
        engine = services.recorder(),
        scope = viewModelScope,
        format = { aimed?.voice ?: VoiceFormat.Opus },
        newFile = { extension -> File(services.recordings.apply { mkdirs() }, "${UUID.randomUUID()}.$extension") },
        now = SystemClock::elapsedRealtime,
    )

    // Hidden content includes what the user was just saying into it.
    private val forget = app.onWipe {
        recorder.close()
        aimed = null
        saved.remove<ArrayList<String?>>("aim")
    }

    init {
        // A finished note survives the process; an unfinished one was closed when the screen paused.
        saved.get<String>("path")?.let { path ->
            recorder.restore(Recording(File(path), saved["duration"] ?: 0L, saved.get<IntArray>("waveform")?.toList().orEmpty()))
        }
        viewModelScope.launch {
            recorder.state.collect { state ->
                val done = (state as? RecorderState.Recorded)?.recording
                saved["path"] = done?.file?.path
                saved["duration"] = done?.durationMs
                saved["waveform"] = done?.waveform?.toIntArray()
            }
        }
    }

    override fun onCleared() {
        forget()
        recorder.close()
    }
}

private const val DraftId = "recording"
private val Running = RecorderState.Recording(0, 0f)

@Composable
fun VoiceScreen(model: VoiceViewModel, chatId: String, replyTo: String?, current: Target, onSent: () -> Unit) {
    val app = LocalApp.current
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val recorder = model.recorder
    val live = recorder.state.collectAsStateWithLifecycle()
    // The level moves twenty times a second; only the ring and the digits follow it.
    val state by remember(live) { derivedStateOf { live.value.let { if (it is RecorderState.Recording) Running else it } } }
    // Follows the chat until a recording starts, then stays with it.
    val fixed = state is RecorderState.Recording || state is RecorderState.Recorded
    val target = model.aimed?.takeIf { fixed }?.copy(quote = current.quote) ?: current
    var refused by rememberSaveable { mutableStateOf(false) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        refused = !granted
        if (granted) recorder.toggle()
    }
    fun allowed() = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    val ambient = LocalAmbient.current
    LaunchedEffect(ambient) { if (ambient) recorder.interrupt() }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { recorder.interrupt() }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { if (allowed()) refused = false }
    val here = remember { AtomicBoolean(true) }
    DisposableEffect(Unit) {
        onDispose {
            here.set(false)
            recorder.interrupt()
            app.player.stop()
        }
    }

    if (refused) {
        StateScreen(
            Icons.Outlined.MicOff, "No microphone", "Allow the microphone to record voice messages.",
            StateAction("Settings", Icons.Outlined.Settings) {
                context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
            },
        )
        return
    }

    ScreenScaffold {
        when (val now = state) {
            is RecorderState.Recorded -> Review(
                now.recording, target,
                onPlay = { app.player.toggle(DraftId, plain = true) { Outcome.Ok(VoiceAudio.Stored(now.recording.file)) } },
                onDiscard = {
                    app.player.stop()
                    recorder.discard()
                },
                onSend = {
                    app.player.stop()
                    recorder.handOver()?.let { recording ->
                        app.sendVoice(
                            chatId, recording, replyTo, target.route,
                            onStored = {
                                haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                                if (here.get()) onSent()
                            },
                            // Not stored: the note is the user's again, if there still is a screen to keep it on.
                            onFailed = { if (here.get()) recorder.restore(recording) else recording.file.delete() },
                        )
                    }
                },
            )
            RecorderState.HandedOver -> Unit
            else -> Record(now, live, target) {
                app.player.stop()
                if (now !is RecorderState.Recording) model.aim(target)
                if (now is RecorderState.Recording || allowed()) recorder.toggle() else ask.launch(Manifest.permission.RECORD_AUDIO)
            }
        }
    }
}

/** The size of the two clocks here. In dp: the ring and the bars around them do not grow with the font either. */
@Composable
private fun digits(size: Dp) = TextStyle(fontSize = with(LocalDensity.current) { size.toSp() }, fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum")

/** One line: which message the recording answers, and over which network it goes. */
@Composable
private fun TargetLine(target: Target, modifier: Modifier) {
    val name = networkName(target.network)
    val spoken = listOfNotNull(target.quote?.let { "Replying to $it" }, name?.let { "via $it" }).joinToString(", ")
    if (spoken.isEmpty()) return
    Row(modifier.clearAndSetSemantics { contentDescription = spoken }, verticalAlignment = Alignment.CenterVertically) {
        if (name != null) {
            NetworkGlyph(target.network!!, 13.dp, color = Ink.TextSecondary, cutout = Ink.Background)
        } else {
            Icon(Icons.AutoMirrored.Outlined.Reply, null, Modifier.size(14.dp), tint = Ink.TextSecondary)
        }
        Spacer(Modifier.width(5.dp))
        Text(target.quote ?: "via $name", style = Type.Preview, color = Ink.TextSecondary, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun Record(state: RecorderState, live: State<RecorderState>, target: Target, onToggle: () -> Unit) {
    val recording = state is RecorderState.Recording
    val still = LocalReduceMotion.current
    val view = LocalView.current
    // Dimming would end the recording, so the screen stays on while one runs.
    DisposableEffect(recording) {
        view.keepScreenOn = recording
        onDispose { view.keepScreenOn = false }
    }
    val level = remember { Animatable(0f) }
    LaunchedEffect(recording, still) {
        if (!recording) return@LaunchedEffect level.snapTo(0f)
        snapshotFlow { (live.value as? RecorderState.Recording)?.level ?: 0f }.collectLatest {
            if (still) level.snapTo(it) else level.animateTo(it, tween(90))
        }
    }
    val time by remember(live) { derivedStateOf { Times.duration((live.value as? RecorderState.Recording)?.elapsedMs ?: 0) } }
    val hint by remember(live, target) { derivedStateOf { advice(live.value, target) } }
    // A large hint needs the room of a large ring, or the time ends up under the clock.
    val large = LocalDensity.current.fontScale > 1.15f
    Column(Modifier.fillMaxSize().padding(start = 24.dp, end = 24.dp, top = if (large) 12.dp else 0.dp), Arrangement.Center, Alignment.CenterHorizontally) {
        // Before the recording there is no time to show, but a reply has to say what it answers.
        if (target.quote != null && !recording) TargetLine(target, Modifier.padding(bottom = 8.dp)) else Text(
            time, Modifier.semantics { contentDescription = if (recording) "Recording" else "Ready to record" },
            style = digits(26.dp), color = if (recording) Ink.Text else Ink.TextTertiary,
        )
        // The chat can move to a network without voice while this screen is open.
        val enabled = recording || target.voice != null
        val ring = if (recording) Ink.Danger else if (enabled) LocalPalette.current.accentFill else Ink.Border
        Box(
            Modifier.padding(vertical = if (large) 2.dp else 4.dp).size(if (large) 86.dp else 98.dp).drawBehind {
                if (recording) drawCircle(ring.copy(alpha = .28f), radius = size.minDimension / 2 * (.72f + .28f * level.value))
            }.clip(Radius.Pill).clickable(enabled = enabled, role = Role.Button, onClick = onToggle)
                .semantics { contentDescription = if (recording) "Stop recording" else "Start recording" },
            Alignment.Center,
        ) {
            Box(Modifier.size(if (large) 62.dp else 68.dp).clip(Radius.Pill).background(ring), Alignment.Center) {
                Icon(if (recording) Icons.Filled.Stop else Icons.Filled.Mic, null, Modifier.size(32.dp), tint = Color.White)
            }
        }
        Text(
            hint, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = Type.Preview, color = if (state == RecorderState.Failed) Ink.Danger else Ink.TextSecondary, textAlign = TextAlign.Center,
        )
    }
}

private fun advice(state: RecorderState, target: Target): String {
    if (state is RecorderState.Recording) {
        val left = RecorderController.MaxMs - state.elapsedMs
        return if (left <= 30_000) "${(left + 999) / 1000} s left" else "Tap to stop"
    }
    return when {
        target.voice == null -> "No voice messages here"
        (state as? RecorderState.Ready)?.tooShort == true -> "Too short, try again"
        state == RecorderState.Failed -> "The microphone is busy"
        // With several networks to choose from, the one it goes to is what the user must know first.
        else -> networkName(target.network)?.let { "Record for $it" } ?: "Tap to record"
    }
}

@Composable
private fun Review(recording: Recording, target: Target, onPlay: () -> Unit, onDiscard: () -> Unit, onSend: () -> Unit) {
    val app = LocalApp.current
    val phase by app.player.state.select { it.of(DraftId).phase }
    val playback = app.player.state.collectAsStateWithLifecycle()
    val time by remember(playback, recording) {
        derivedStateOf { playback.value.of(DraftId).let { Times.duration(if (it.phase == PlayPhase.Idle) recording.durationMs else it.positionMs) } }
    }
    val accent = LocalPalette.current.accent
    val side = LocalConfiguration.current.screenWidthDp.dp * .6f
    Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
        TargetLine(target, Modifier.padding(horizontal = 34.dp))
        Text(time, style = digits(24.dp), color = Ink.Text)
        Spacer(Modifier.height(if (target.quote != null || target.network != null) 4.dp else 8.dp))
        Box(
            Modifier.width(side).height(34.dp).clearAndSetSemantics { }.drawBehind {
                val bars = 26
                val slot = size.width / bars
                val width = slot * .55f
                val reached = playback.value.of(DraftId).progress * bars
                repeat(bars) { i ->
                    val peak = recording.waveform.getOrElse(i * recording.waveform.size / bars) { 0 } / 1024f
                    val height = (size.height * peak).coerceAtLeast(width)
                    drawRoundRect(
                        if (i < reached) accent else Ink.TextTertiary,
                        Offset(i * slot + (slot - width) / 2, (size.height - height) / 2), Size(width, height), CornerRadius(width / 2),
                    )
                }
            },
        )
        Spacer(Modifier.height(12.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Round(Icons.Outlined.DeleteOutline, "Discard", Ink.Selected, onDiscard)
            Round(
                if (phase == PlayPhase.Playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                if (phase == PlayPhase.Playing) "Pause" else "Listen", Ink.Selected, onPlay,
            )
            Round(Icons.AutoMirrored.Filled.Send, "Send voice message", LocalPalette.current.accentFill, onSend, wide = true)
        }
    }
}

@Composable
private fun Round(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, fill: Color, onClick: () -> Unit, wide: Boolean = false) {
    Box(
        Modifier.size(if (wide) 60.dp else 48.dp, if (wide) 52.dp else 48.dp).clip(RoundedCornerShape(26.dp)).background(fill)
            .clickable(role = Role.Button, onClick = onClick).semantics { contentDescription = label },
        Alignment.Center,
    ) { Icon(icon, null, Modifier.size(24.dp), tint = Color.White) }
}
