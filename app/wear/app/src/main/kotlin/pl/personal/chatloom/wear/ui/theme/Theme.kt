// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.theme

import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.material3.ColorScheme
import androidx.wear.compose.material3.MaterialTheme
import pl.personal.chatloom.wear.data.Hello

/** `NotionType`, one step denser. Weights and roles stay the same. */
object Type {
    val Title = TextStyle(fontSize = 16.sp, lineHeight = 20.sp, fontWeight = FontWeight.SemiBold)
    val Name = TextStyle(fontSize = 15.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium)
    val NameStrong = Name.copy(fontWeight = FontWeight.Bold)
    val Message = TextStyle(fontSize = 15.sp, lineHeight = 19.sp)
    val Preview = TextStyle(fontSize = 13.sp, lineHeight = 16.sp)
    val Label = TextStyle(fontSize = 14.sp, lineHeight = 18.sp, fontWeight = FontWeight.Medium)
    val Meta = TextStyle(fontSize = 12.sp, lineHeight = 15.sp)
    val Micro = TextStyle(fontSize = 11.sp, lineHeight = 13.sp, fontWeight = FontWeight.Medium)
}

object Radius {
    val Bubble = 18.dp
    val Joined = 4.dp
    val Row = RoundedCornerShape(22.dp)
    val Card = RoundedCornerShape(20.dp)
    val Pill = RoundedCornerShape(percent = 50)
}

val LocalPalette = staticCompositionLocalOf { WatchPalette(Hello()) }

@Composable
fun ChatLoomTheme(hello: Hello, content: @Composable () -> Unit) {
    val palette = remember(hello.accent, hello.bubbleTop, hello.bubbleBottom) { WatchPalette(hello) }
    val colors = remember(palette) {
        ColorScheme(
            primary = palette.accentFill,
            primaryDim = palette.accentFill,
            primaryContainer = palette.accentTint,
            onPrimary = Color.White,
            onPrimaryContainer = Ink.Text,
            secondary = Ink.Text,
            secondaryDim = Ink.TextSecondary,
            secondaryContainer = Ink.Selected,
            onSecondary = Ink.Background,
            onSecondaryContainer = Ink.Text,
            tertiary = palette.accent,
            tertiaryContainer = Ink.Selected,
            onTertiaryContainer = Ink.Text,
            surfaceContainerLow = Ink.Surface,
            surfaceContainer = Ink.Surface,
            surfaceContainerHigh = Ink.Selected,
            onSurface = Ink.Text,
            onSurfaceVariant = Ink.TextSecondary,
            outline = Ink.Border,
            outlineVariant = Ink.Border,
            background = Ink.Background,
            onBackground = Ink.Text,
            error = Ink.Danger,
            onError = Color.White,
            errorContainer = Ink.Danger,
            onErrorContainer = Color.White,
        )
    }
    CompositionLocalProvider(LocalPalette provides palette) {
        MaterialTheme(colorScheme = colors, content = content)
    }
}
