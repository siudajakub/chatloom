// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.components

import android.hardware.display.DisplayManager
import android.os.Handler
import android.os.Looper
import android.view.Display
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.wear.compose.foundation.AmbientMode
import androidx.wear.compose.foundation.AmbientTickEffect
import androidx.wear.compose.foundation.rememberAmbientModeManager
import androidx.wear.compose.material3.Text
import java.time.Clock
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.rememberMinute
import pl.personal.chatloom.wear.ui.theme.Ink

/** True while the watch dims to its low-power display. */
val LocalAmbient = compositionLocalOf { false }

// The manager lives in the watch's shared library, which older images lack.
private val hasAmbientManager by lazy {
    runCatching { Class.forName("com.google.wear.services.ambient.AmbientManager") }.isSuccess
}

/** [ticks] counts the moments the system wakes a dimmed screen: a timer of our own would sleep with the processor. */
@Immutable
data class Ambient(val on: Boolean = false, val ticks: Int = 0)

@Composable
fun rememberAmbient(): Ambient {
    var ticks by remember { mutableIntStateOf(0) }
    val reported = if (hasAmbientManager && LocalActivity.current != null) {
        val manager = rememberAmbientModeManager()
        manager.AmbientTickEffect(remember<() -> Unit> { { ticks++ } })
        manager.currentAmbientMode is AmbientMode.Ambient
    } else {
        false
    }
    return Ambient(reported || rememberDisplayDimmed(), ticks)
}

/** Second source for the same fact: watches that keep an activity visible without telling it. */
@Composable
private fun rememberDisplayDimmed(): Boolean {
    val manager = LocalContext.current.getSystemService(DisplayManager::class.java)
    fun dimmed() = manager.getDisplay(Display.DEFAULT_DISPLAY)?.state.let {
        it == Display.STATE_DOZE || it == Display.STATE_DOZE_SUSPEND || it == Display.STATE_ON_SUSPEND || it == Display.STATE_OFF
    }
    var state by remember { mutableStateOf(dimmed()) }
    DisposableEffect(manager) {
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(id: Int) = Unit
            override fun onDisplayRemoved(id: Int) = Unit
            override fun onDisplayChanged(id: Int) {
                if (id == Display.DEFAULT_DISPLAY) state = dimmed()
            }
        }
        manager.registerDisplayListener(listener, Handler(Looper.getMainLooper()))
        onDispose { manager.unregisterDisplayListener(listener) }
    }
    return state
}

/** Only the time: no names, no text, few lit pixels, and a little elsewhere each minute to spare them. */
@Composable
fun AmbientScreen(clock: Clock, ticks: Int, modifier: Modifier = Modifier) {
    val minute by rememberMinute(clock, LocalLifecycleOwner.current)
    val now = remember(minute, ticks) { clock.millis() }
    val step = (now / 60_000 % 5).toInt() - 2
    Box(modifier.fillMaxSize().background(Ink.Background), contentAlignment = Alignment.Center) {
        Text(
            LocalTimes.current.face(now), Modifier.offset(x = (step * 3).dp, y = (step * step - 2).dp),
            color = Ink.TextSecondary, fontSize = 32.sp, fontWeight = FontWeight.Light,
        )
    }
}
