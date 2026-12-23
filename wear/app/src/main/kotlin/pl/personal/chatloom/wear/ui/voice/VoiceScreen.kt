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
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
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
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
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
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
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
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Recording
import pl.personal.chatloom.wear.data.VoiceAudio
import pl.personal.chatloom.wear.ui.AppViewModel
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.components.LocalAmbient
import pl.personal.chatloom.wear.ui.state.StateAction
import pl.personal.chatloom.wear.ui.state.StateScreen
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

class VoiceViewModel(app: AppViewModel, format: VoiceFormat, private val saved: SavedStateHandle) : ViewModel() {
    private val services = app.services
    val recorder = RecorderController(
        engine = services.recorder(),
        scope = viewModelScope,
        format = format,
        newFile = { extension -> File(services.recordings.apply { mkdirs() }, "${UUID.randomUUID()}.$extension") },
        now = SystemClock::elapsedRealtime,
    )

    // Hidden content includes what the user was just saying into it.
    private val forget = app.onWipe(recorder::close)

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

@Composable
fun VoiceScreen(model: VoiceViewModel, chatId: String, onSent: () -> Unit) {
    val app = LocalApp.current
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val recorder = model.recorder
    val state by recorder.state.collectAsStateWithLifecycle()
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
                now.recording,
                onPlay = { app.player.toggle(DraftId) { Outcome.Ok(VoiceAudio.Stored(now.recording.file)) } },
                onDiscard = {
                    app.player.stop()
                    recorder.discard()
                },
                onSend = {
                    app.player.stop()
                    recorder.handOver()?.let { recording ->
                        app.sendVoice(
                            chatId, recording,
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
            else -> Record(now) {
                app.player.stop()
                if (now is RecorderState.Recording || allowed()) recorder.toggle() else ask.launch(Manifest.permission.RECORD_AUDIO)
            }
        }
    }
}

@Composable
private fun Record(state: RecorderState, onToggle: () -> Unit) {
    val recording = state as? RecorderState.Recording
    val still = LocalReduceMotion.current
    val view = LocalView.current
    // Dimming would end the recording, so the screen stays on while one runs.
    DisposableEffect(recording != null) {
        view.keepScreenOn = recording != null
        onDispose { view.keepScreenOn = false }
    }
    val level by animateFloatAsState(recording?.level ?: 0f, if (still) snap() else tween(90), label = "level")
    val left = RecorderController.MaxMs - (recording?.elapsedMs ?: 0)
    Column(Modifier.fillMaxSize().padding(horizontal = 24.dp), Arrangement.Center, Alignment.CenterHorizontally) {
        Text(
            Times.duration(recording?.elapsedMs ?: 0),
            Modifier.semantics { contentDescription = if (recording != null) "Recording" else "Ready to record" },
            style = TextStyle(fontSize = 26.sp, fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum"),
            color = if (recording != null) Ink.Text else Ink.TextTertiary,
        )
        val ring = if (recording != null) Ink.Danger else LocalPalette.current.accentFill
        Box(
            Modifier.padding(vertical = 4.dp).size(98.dp).drawBehind {
                if (recording != null) drawCircle(ring.copy(alpha = .28f), radius = size.minDimension / 2 * (.72f + .28f * level))
            }.clip(Radius.Pill).clickable(role = Role.Button, onClick = onToggle)
                .semantics { contentDescription = if (recording != null) "Stop recording" else "Start recording" },
            Alignment.Center,
        ) {
            Box(Modifier.size(68.dp).clip(Radius.Pill).background(ring), Alignment.Center) {
                Icon(if (recording != null) Icons.Filled.Stop else Icons.Filled.Mic, null, Modifier.size(32.dp), tint = Color.White)
            }
        }
        Text(
            when {
                recording != null && left <= 30_000 -> "${(left + 999) / 1000} s left"
                recording != null -> "Tap to stop"
                (state as? RecorderState.Ready)?.tooShort == true -> "Too short, try again"
                state == RecorderState.Failed -> "The microphone is busy"
                else -> "Tap to record"
            },
            Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = Type.Preview, color = if (state == RecorderState.Failed) Ink.Danger else Ink.TextSecondary, textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun Review(recording: Recording, onPlay: () -> Unit, onDiscard: () -> Unit, onSend: () -> Unit) {
    val app = LocalApp.current
    val all by app.player.state.collectAsStateWithLifecycle()
    val playback = all.of(DraftId)
    val accent = LocalPalette.current.accent
    val side = LocalConfiguration.current.screenWidthDp.dp * .6f
    Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
        Text(
            Times.duration(if (playback.phase == PlayPhase.Idle) recording.durationMs else playback.positionMs),
            style = TextStyle(fontSize = 24.sp, fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum"), color = Ink.Text,
        )
        Spacer(Modifier.height(8.dp))
        Box(
            Modifier.width(side).height(34.dp).clearAndSetSemantics { }.drawBehind {
                val bars = 26
                val slot = size.width / bars
                val width = slot * .55f
                repeat(bars) { i ->
                    val peak = recording.waveform.getOrElse(i * recording.waveform.size / bars) { 0 } / 1024f
                    val height = (size.height * peak).coerceAtLeast(width)
                    drawRoundRect(
                        if (i < playback.progress * bars) accent else Ink.TextTertiary,
                        Offset(i * slot + (slot - width) / 2, (size.height - height) / 2), Size(width, height), CornerRadius(width / 2),
                    )
                }
            },
        )
        Spacer(Modifier.height(12.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Round(Icons.Outlined.DeleteOutline, "Discard", Ink.Selected, onDiscard)
            Round(
                if (playback.phase == PlayPhase.Playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                if (playback.phase == PlayPhase.Playing) "Pause" else "Listen", Ink.Selected, onPlay,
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
