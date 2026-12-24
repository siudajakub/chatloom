// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.VolumeOff
import androidx.compose.material.icons.automirrored.outlined.VolumeUp
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material.icons.outlined.Remove
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.rotary.onPreRotaryScrollEvent
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.material3.Icon
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.components.lowerEdge
import pl.personal.chatloom.wear.ui.components.step
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette

/**
 * Turns movements of the bezel or the crown into single steps. A bezel sends
 * one large movement per click, a crown many small ones; either way no
 * movement is worth more than one step, so the volume never jumps.
 */
internal class VolumeDial(private val stepPx: Float) {
    private var sum = 0f
    private var last = Long.MIN_VALUE / 2

    /** 1 for a step louder, -1 for one quieter, 0 for none yet. */
    fun turn(pixels: Float, at: Long): Int {
        // Half a step from before the pause, or in the other direction, does not count.
        if (at - last > RestMs || sum * pixels < 0) sum = 0f
        last = at
        sum += pixels
        if (abs(sum) < stepPx) return 0
        return (if (sum > 0) 1 else -1).also { sum = 0f }
    }

    /** The note has ended under a finger that still turns: that must not throw the list about. */
    fun stillTurning(at: Long): Boolean = (at - last <= RestMs).also { if (it) last = at }

    private companion object {
        const val RestMs = 500L
    }
}

/** Around all screens: while a voice note plays the bezel sets its volume, otherwise it scrolls as ever. */
@Composable
fun Modifier.bezelVolume(player: VoicePlayer): Modifier {
    val step = with(LocalDensity.current) { 24.dp.toPx() }
    val dial = remember(step) { VolumeDial(step) }
    val haptics = LocalHapticFeedback.current
    return onPreRotaryScrollEvent { event ->
        if (player.volume.value == null) {
            dial.stillTurning(event.uptimeMillis)
        } else {
            val turned = dial.turn(event.verticalScrollPixels, event.uptimeMillis)
            if (turned != 0 && player.turnVolume(louder = turned > 0)) haptics.step()
            true
        }
    }
}

/** The level along the left edge, for a moment after each change; the scroll indicator has the right one. */
@Composable
fun VolumeArc(player: VoicePlayer) {
    val volume by player.volume.collectAsStateWithLifecycle()
    var shown by remember { mutableStateOf<Volume?>(null) }
    var before by remember { mutableStateOf<Volume?>(null) }
    LaunchedEffect(volume) {
        val changed = before != null && volume != null
        before = volume
        shown = volume.takeIf { changed }
        if (!changed) return@LaunchedEffect
        delay(ArcMs)
        shown = null
    }
    val now = shown ?: return
    val accent = LocalPalette.current.accent
    Canvas(Modifier.fillMaxSize()) {
        val width = 6.dp.toPx()
        val inset = width / 2 + 3.dp.toPx()
        val area = Size(size.width - 2 * inset, size.height - 2 * inset)
        val stroke = Stroke(width, cap = StrokeCap.Round)
        drawArc(Ink.Border, 180f - ArcSweep / 2, ArcSweep, false, Offset(inset, inset), area, style = stroke)
        // From the bottom up, as every volume bar.
        val filled = ArcSweep * now.share
        if (filled > 0f) drawArc(accent, 180f + ArcSweep / 2 - filled, filled, false, Offset(inset, inset), area, style = stroke)
    }
}

private const val ArcMs = 1_500L
private const val ArcSweep = 64f

/** The same by touch, in the place of the reply button. Draw it only while [VoicePlayer.volume] is known. */
@Composable
fun VolumeBar(volume: Volume, modifier: Modifier = Modifier) {
    val app = LocalApp.current
    val screen = LocalConfiguration.current.screenHeightDp.dp
    val accent = LocalPalette.current.accent
    val haptics = LocalHapticFeedback.current
    fun turn(louder: Boolean) {
        if (app.player.turnVolume(louder)) haptics.step()
    }
    Row(
        modifier.size(screen * .78f, 52.dp).lowerEdge(Ink.Selected, screen)
            .semantics { stateDescription = "Volume ${(volume.share * 100).roundToInt()} percent" },
        Arrangement.SpaceBetween, Alignment.CenterVertically,
    ) {
        Step(Icons.Outlined.Remove, "Quieter", volume.level > 0, Alignment.CenterEnd) { turn(louder = false) }
        Box(Modifier.padding(bottom = 4.dp).size(38.dp, 32.dp), Alignment.TopCenter) {
            Icon(if (volume.level > 0) Icons.AutoMirrored.Outlined.VolumeUp else Icons.AutoMirrored.Outlined.VolumeOff, null, Modifier.size(20.dp), tint = Ink.TextSecondary)
            Box(
                Modifier.align(Alignment.BottomCenter).size(38.dp, 4.dp).drawBehind {
                    val round = CornerRadius(size.height / 2)
                    drawRoundRect(Ink.TextTertiary, cornerRadius = round)
                    drawRoundRect(accent, size = Size(size.width * volume.share, size.height), cornerRadius = round)
                },
            )
        }
        Step(Icons.Outlined.Add, "Louder", volume.level < volume.max, Alignment.CenterStart) { turn(louder = true) }
    }
}

@Composable
private fun Step(icon: ImageVector, label: String, enabled: Boolean, at: Alignment, onClick: () -> Unit) {
    Box(
        Modifier.width(54.dp).fillMaxHeight().clickable(enabled = enabled, role = Role.Button, onClick = onClick).semantics { contentDescription = label },
        at,
    ) { Icon(icon, null, Modifier.padding(start = 8.dp, end = 8.dp, bottom = 4.dp).size(24.dp), tint = if (enabled) Ink.Text else Ink.TextTertiary) }
}
