// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.CurvedTextStyle
import androidx.wear.compose.foundation.curvedComposable
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.TimeSource
import androidx.wear.compose.material3.TimeText
import androidx.wear.compose.material3.curvedText
import androidx.wear.compose.material3.timeTextCurvedText
import androidx.wear.compose.material3.timeTextSeparator
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.theme.Ink

/**
 * The time, with a title or a warning beside it on the same arc. The warning
 * is the offline banner: it is always in view and never moves the content.
 * What scrolls below fades out under it, on every screen.
 */
@Composable
fun StatusTimeText(warning: String?, title: String? = null) {
    val style = MaterialTheme.typography.arcSmall
    val times = LocalTimes.current
    val now = LocalNow.current
    val face by remember(times, now) { derivedStateOf { times.face(now.value) } }
    val label = listOfNotNull(title, warning).joinToString(" · ")
    val density = LocalDensity.current
    val glyph = with(density) { style.fontSize.toDp() }
    val radius = LocalConfiguration.current.screenWidthDp.dp / 2
    val measurer = rememberTextMeasurer(cacheSize = 1)
    // How far the words reach along the arc: the scrim must not darken more than that.
    val reach = remember(label, density, style, radius) {
        val all = if (label.isEmpty()) "00:00" else "$label · 00:00"
        val width = with(density) { measurer.measure(all, TextStyle(fontSize = style.fontSize, fontWeight = style.fontWeight)).size.width.toDp() }
        (Math.toDegrees((width / 2 / (radius - glyph)).toDouble()).toFloat() + 3f).coerceAtMost(LongestArc / 2 + 3f)
    }
    val scrim = if (label.isEmpty()) Modifier.ringScrim(reach, 2.dp + glyph, 7.dp) else Modifier.ringScrim(reach, 3.dp + glyph, 11.dp)
    Box(Modifier.fillMaxSize().then(scrim)) {
        TimeText(
            backgroundColor = Color.Transparent,
            maxSweepAngle = if (label.isEmpty()) 70f else LongestArc,
            // The app's own minute, so ages in the rows and the time above them agree.
            timeSource = object : TimeSource {
                @Composable override fun currentTime() = face
            },
        ) { time ->
            if (label.isNotEmpty()) {
                title?.let { curvedText(it, style = style.merge(CurvedTextStyle(color = Ink.Text)), overflow = TextOverflow.Ellipsis) }
                if (title != null && warning != null) timeTextSeparator()
                warning?.let { curvedText(it, style = style.merge(CurvedTextStyle(color = Ink.Warning))) }
                timeTextSeparator()
            }
            timeTextCurvedText(time, style.merge(CurvedTextStyle(color = if (label.isEmpty()) Color.Unspecified else Ink.TextSecondary)))
            if (warning != null) {
                // Curved text is silent for TalkBack; this says the same once.
                curvedComposable {
                    Box(Modifier.size(1.dp).semantics { contentDescription = "Phone not connected"; liveRegion = LiveRegionMode.Polite })
                }
            }
        }
    }
}

private const val LongestArc = 118f
