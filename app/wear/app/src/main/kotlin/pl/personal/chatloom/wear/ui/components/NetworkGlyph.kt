// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Send
import androidx.compose.material.icons.outlined.ChatBubbleOutline
import androidx.compose.material.icons.outlined.HeadsetMic
import androidx.compose.material.icons.outlined.Language
import androidx.compose.material.icons.outlined.Sms
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.unit.Dp
import androidx.wear.compose.material3.Icon
import pl.personal.chatloom.wear.ui.theme.Ink

private fun glyphKey(network: String) = when (val key = network.lowercase()) {
    "facebookgo", "facebook" -> "messenger"
    "instagramgo" -> "instagram"
    else -> key
}

/** The network's own name, for labels and TalkBack; null when there is nothing worth saying. */
fun networkName(network: String?): String? = when (val key = network?.let(::glyphKey)) {
    null, "", "matrix" -> null
    "whatsapp" -> "WhatsApp"
    "sms" -> "SMS"
    "imessage" -> "iMessage"
    "linkedin" -> "LinkedIn"
    "googlechat" -> "Google Chat"
    "gmessages" -> "Google Messages"
    "twitter" -> "X"
    else -> key.replaceFirstChar(Char::uppercase)
}

/** `NotionNetworkGlyph` of the phone app: monochrome marks on a 32-unit canvas. */
@Composable
fun NetworkGlyph(network: String, size: Dp, modifier: Modifier = Modifier, color: Color = Ink.Text, cutout: Color = Ink.Border) {
    when (val key = glyphKey(network)) {
        "slack", "instagram", "messenger", "whatsapp" -> Canvas(modifier.size(size)) {
            scale(this.size.width / 32f, this.size.height / 32f, Offset.Zero) { drawGlyph(key, color, cutout) }
        }
        else -> Icon(
            when (key) {
                "telegram" -> Icons.AutoMirrored.Outlined.Send
                "signal" -> Icons.Outlined.ChatBubbleOutline
                "discord" -> Icons.Outlined.HeadsetMic
                "sms", "imessage", "gmessages" -> Icons.Outlined.Sms
                else -> Icons.Outlined.Language
            },
            contentDescription = null,
            modifier = modifier.size(size),
            tint = color,
        )
    }
}

// Geometry copied from _NetworkGlyphPainter; only the strokes are heavier,
// because a watch badge draws the mark at 10 dp.
private fun DrawScope.drawGlyph(key: String, color: Color, cutout: Color) {
    val stroke = Stroke(width = 3f, cap = StrokeCap.Round, join = StrokeJoin.Round)
    when (key) {
        "slack" -> {
            listOf(
                Offset(13f, 3f) to Offset(13f, 14f), Offset(21f, 18f) to Offset(21f, 29f),
                Offset(18f, 13f) to Offset(29f, 13f), Offset(3f, 21f) to Offset(14f, 21f),
            ).forEach { (from, to) -> drawLine(color, from, to, strokeWidth = 5f, cap = StrokeCap.Round) }
            listOf(Offset(5f, 13f), Offset(21f, 5f), Offset(27f, 21f), Offset(13f, 27f))
                .forEach { drawCircle(color, 2.5f, it) }
        }
        "instagram" -> {
            drawRoundRect(color, Offset(3f, 3f), Size(26f, 26f), CornerRadius(7f), style = stroke)
            drawCircle(color, 6f, Offset(16f, 16f), style = stroke)
            drawCircle(color, 1.8f, Offset(24f, 8f))
        }
        else -> {
            val bubble = Path().apply {
                moveTo(5f, 24f); lineTo(3f, 29f); lineTo(10f, 27f)
                arcToRad(Rect(Offset(3f, 2f), Size(26f, 26f)), 2.05f, -5.75f, false)
                close()
            }
            if (key == "messenger") {
                drawPath(bubble, color)
                drawPath(
                    Path().apply {
                        moveTo(8f, 20f); lineTo(15f, 11f); lineTo(19f, 15f)
                        lineTo(25f, 10f); lineTo(18f, 21f); lineTo(14f, 17f); close()
                    },
                    cutout,
                )
            } else {
                drawPath(bubble, color, style = stroke)
                drawPath(
                    Path().apply {
                        moveTo(11f, 8f); lineTo(9f, 10f)
                        quadraticTo(8f, 15f, 16f, 22f); quadraticTo(21f, 26f, 24f, 20f)
                        lineTo(19f, 17f); lineTo(17f, 19f)
                        quadraticTo(12f, 16f, 12f, 13f); lineTo(14f, 12f); close()
                    },
                    color,
                )
            }
        }
    }
}
