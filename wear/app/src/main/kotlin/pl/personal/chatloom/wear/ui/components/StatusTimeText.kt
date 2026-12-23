// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.CurvedTextStyle
import androidx.wear.compose.foundation.curvedComposable
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.TimeSource
import androidx.wear.compose.material3.TimeText
import androidx.wear.compose.material3.TimeTextDefaults
import androidx.wear.compose.material3.curvedText
import androidx.wear.compose.material3.timeTextCurvedText
import androidx.wear.compose.material3.timeTextSeparator
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.theme.Ink

/**
 * The time, with a title or a warning beside it on the same arc. The warning
 * is the offline banner: it is always in view and never moves the content.
 */
@Composable
fun StatusTimeText(warning: String?, title: String? = null) {
    val style = MaterialTheme.typography.arcSmall
    val face = LocalTimes.current.face(LocalNow.current)
    TimeText(
        // The conversation fades out under a title by itself; a solid arc would cut into its bubbles.
        backgroundColor = if (title == null) TimeTextDefaults.backgroundColor() else Color.Transparent,
        maxSweepAngle = if (title == null && warning == null) 70f else 118f,
        // The app's own minute, so ages in the rows and the time above them agree.
        timeSource = object : TimeSource {
            @Composable override fun currentTime() = face
        },
    ) { time ->
        val label = listOfNotNull(title, warning).joinToString(" · ")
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

/** Fades what scrolls under a curved title: a ring as wide as the text, along the upper edge only. */
fun Modifier.fadeUnderTitle() = graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
    drawContent()
    val radius = size.minDimension / 2
    val height = radius * .62f
    clipRect(bottom = height) {
        drawRect(
            Brush.radialGradient(
                1 - 34.dp.toPx() / radius to Color.Black, 1 - 21.dp.toPx() / radius to Color.Transparent,
                center = center, radius = radius,
            ),
            blendMode = BlendMode.DstIn,
        )
    }
}
