// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.PhonelinkOff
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
import androidx.wear.compose.material3.Icon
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
 * Beside a title it is only a sign, because a longer arc would cover the
 * messages. [short] replaces a title that does not fit. What scrolls below
 * fades out under it, on every screen.
 */
@Composable
fun StatusTimeText(warning: String?, title: String? = null, short: String? = null) {
    val style = MaterialTheme.typography.arcSmall
    val times = LocalTimes.current
    val now = LocalNow.current
    val face by remember(times, now) { derivedStateOf { times.face(now.value) } }
    val density = LocalDensity.current
    val glyph = with(density) { style.fontSize.toDp() }
    val radius = LocalConfiguration.current.screenWidthDp.dp / 2
    val measurer = rememberTextMeasurer(cacheSize = 2)
    // How far the words reach along the arc: the scrim must not darken more than that.
    val (name, reach) = remember(title, short, warning, density, style, radius) {
        fun arc(title: String?): Float {
            val words = listOfNotNull(title, warning.takeIf { title == null }, "00:00").joinToString(" · ")
            val text = with(density) { measurer.measure(words, TextStyle(fontSize = style.fontSize, fontWeight = style.fontWeight)).size.width.toDp() }
            val width = if (title != null && warning != null) text + glyph * 1.3f else text
            return Math.toDegrees((width / 2 / (radius - glyph)).toDouble()).toFloat() + 2f
        }
        val whole = arc(title)
        if (title != null && short != null && whole > LongestArc / 2) short to arc(short) else title to whole
    }
    val alone = name == null && warning == null
    val shade = reach.coerceAtMost(LongestArc / 2 + 2f)
    val scrim = if (alone) Modifier.ringScrim(shade, 2.dp + glyph, 7.dp) else Modifier.ringScrim(shade, 3.dp + glyph, 10.dp)
    Box(Modifier.fillMaxSize().then(scrim)) {
        TimeText(
            backgroundColor = Color.Transparent,
            maxSweepAngle = if (alone) 70f else LongestArc,
            // The app's own minute, so ages in the rows and the time above them agree.
            timeSource = object : TimeSource {
                @Composable override fun currentTime() = face
            },
        ) { time ->
            if (name != null) {
                curvedText(name, style = style.merge(CurvedTextStyle(color = Ink.Text)), overflow = TextOverflow.Ellipsis)
                timeTextSeparator()
            } else if (warning != null) {
                curvedText(warning, style = style.merge(CurvedTextStyle(color = Ink.Warning)))
                timeTextSeparator()
            }
            if (warning != null) {
                // Curved text is silent for TalkBack; this says the same once.
                val spoken = Modifier.semantics { contentDescription = "Phone not connected"; liveRegion = LiveRegionMode.Polite }
                curvedComposable {
                    if (name == null) {
                        Box(spoken.size(1.dp))
                    } else {
                        Icon(Icons.Outlined.PhonelinkOff, null, spoken.padding(end = 4.dp).size(glyph * .9f), tint = Ink.Warning)
                    }
                }
            }
            timeTextCurvedText(time, style.merge(CurvedTextStyle(color = if (alone) Color.Unspecified else Ink.TextSecondary)))
        }
    }
}

private const val LongestArc = 114f
