// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.theme

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.toArgb
import androidx.core.graphics.ColorUtils
import pl.personal.chatloom.wear.data.Hello

/** The black (OLED) roles of DESIGN.md, as in `NotionColors.black` on the phone. */
object Ink {
    val Background = Color(0xFF000000)
    val Surface = Color(0xFF141414)
    val Selected = Color(0xFF1F1F1F)
    val Border = Color(0xFF2C2C2C)
    val Text = Color(0xFFE8E7E5)
    val TextSecondary = Color(0xFFAAAAA5)
    val TextTertiary = Color(0xFF7F7F7B)
    val IncomingBubble = Color(0xFF2B2B2B)
    val Danger = Color(0xFFDF5452)
    val Success = Color(0xFF529E72)
    val Warning = Color(0xFFCA9849)
    val Info = Color(0xFF379AD3)
}

@Immutable
data class AvatarColors(val background: Color, val foreground: Color)

/** What the phone's accent becomes on the watch: `NotionPalette.resolve`, balanced intensity. */
@Immutable
class WatchPalette(hello: Hello) {
    private val seed = parseHex(hello.accent) ?: Color(0xFF0A7CFF)

    /** Accent as a foreground on black. */
    val accent = inkOn(seed, Ink.Background)
    val accentFill = fillFor(seed, Color.White)
    val accentTint = accentFill.copy(alpha = .26f).compositeOver(Ink.Surface)
    val bubbleTop = parseHex(hello.bubbleTop) ?: Color(0xFF1868C3)
    val bubbleBottom = parseHex(hello.bubbleBottom) ?: Color(0xFF0E5BB4)
    val bubble = Brush.verticalGradient(listOf(bubbleTop, bubbleBottom))

    fun avatar(name: String): AvatarColors = Avatars[avatarIndex(name)]

    companion object {
        private val AvatarHues = longArrayOf(
            0xFFE5484D, 0xFFF76B15, 0xFFD9A400, 0xFF30A46C, 0xFF12A594, 0xFF0090FF, 0xFF8E4EC6, 0xFFD6409F,
        ).map { Color(it) }

        private val Avatars = AvatarHues.map { hue ->
            val background = hue.copy(alpha = .30f).compositeOver(Ink.Surface)
            AvatarColors(background, inkOn(hue, background))
        }

        /** The hash of `NotionPalette.avatar`, so a person has one colour on both devices. */
        fun avatarIndex(name: String): Int {
            var hash = 0L
            for (unit in name) hash = (hash * 31 + unit.code) and 0x7fffffff
            return (hash % AvatarHues.size).toInt()
        }

        fun parseHex(value: String): Color? =
            value.removePrefix("#").takeIf { it.length == 6 }?.toLongOrNull(16)?.let { Color(0xFF000000 or it) }
    }
}

private const val MinimumContrast = 4.6

internal fun contrast(a: Color, b: Color): Double {
    val x = a.luminance() + .05
    val y = b.luminance() + .05
    return if (x > y) x / y else y / x
}

/** [seed] made darker or lighter until [on] reads on it. */
internal fun fillFor(seed: Color, on: Color): Color = shift(seed, lighten = on.luminance() < .5f) { contrast(on, it) }

/** [seed] made lighter or darker until it reads on [background]. */
internal fun inkOn(seed: Color, background: Color): Color =
    shift(seed, lighten = background.luminance() < .5f) { contrast(it, background) }

private fun shift(seed: Color, lighten: Boolean, ratio: (Color) -> Double): Color {
    val hsl = FloatArray(3)
    ColorUtils.colorToHSL(seed.toArgb(), hsl)
    var color = seed
    repeat(100) {
        if (ratio(color) >= MinimumContrast) return color
        hsl[2] = (hsl[2] + if (lighten) .01f else -.01f).coerceIn(0f, 1f)
        color = Color(ColorUtils.HSLToColor(hsl))
    }
    return color
}
