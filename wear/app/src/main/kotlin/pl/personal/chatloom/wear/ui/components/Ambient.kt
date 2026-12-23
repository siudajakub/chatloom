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
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.AmbientMode
import androidx.wear.compose.foundation.rememberAmbientModeManager
import androidx.wear.compose.material3.Text
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.theme.Ink

/** True while the watch dims to its low-power display. */
val LocalAmbient = compositionLocalOf { false }

// The manager lives in the watch's shared library, which older images lack.
private val hasAmbientManager by lazy {
    runCatching { Class.forName("com.google.wear.services.ambient.AmbientManager") }.isSuccess
}

@Composable
fun rememberAmbient(): Boolean {
    val reported = if (hasAmbientManager && LocalActivity.current != null) {
        rememberAmbientModeManager().currentAmbientMode is AmbientMode.Ambient
    } else {
        false
    }
    return reported || rememberDisplayDimmed()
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

/** Only the time: no names, no text, few lit pixels. */
@Composable
fun AmbientScreen(modifier: Modifier = Modifier) {
    Box(modifier.fillMaxSize().background(Ink.Background), contentAlignment = Alignment.Center) {
        Text(LocalTimes.current.face(LocalNow.current), color = Ink.TextSecondary, fontSize = 32.sp, fontWeight = FontWeight.Light)
    }
}
