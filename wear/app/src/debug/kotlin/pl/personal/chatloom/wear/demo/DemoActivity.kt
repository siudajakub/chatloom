// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.demo

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.viewModels
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import java.io.File
import pl.personal.chatloom.wear.WearApp
import pl.personal.chatloom.wear.androidServices
import pl.personal.chatloom.wear.ui.AppViewModel

/**
 * The whole app on invented data, for an emulator without a phone:
 * `adb shell am start -S -n pl.personal.chat/pl.personal.chatloom.wear.demo.DemoActivity --es screen chat`.
 * Names: [DemoScreen].
 */
class DemoActivity : ComponentActivity() {
    private val app: AppViewModel by viewModels {
        viewModelFactory {
            initializer {
                val repository = FakeWatchRepository(System::currentTimeMillis, File(cacheDir, "demo"), latencyMs = 600)
                DemoScreen.of(intent.getStringExtra(ExtraScreen)).prepare(repository)
                AppViewModel(androidServices(repository), createSavedStateHandle())
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val screen = DemoScreen.of(intent.getStringExtra(ExtraScreen))
        setContent {
            val navigation = rememberSwipeDismissableNavController()
            WearApp(app, navigation = navigation)
            LaunchedEffect(Unit) { if (savedInstanceState == null) screen.open(app, navigation) }
        }
    }

    companion object {
        const val ExtraScreen = "screen"
    }
}
