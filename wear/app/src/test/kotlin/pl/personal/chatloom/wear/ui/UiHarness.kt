// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.ComposeContentTestRule
import androidx.lifecycle.SavedStateHandle
import androidx.navigation.NavHostController
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import java.io.File
import java.nio.file.Files
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import pl.personal.chatloom.wear.WearApp
import pl.personal.chatloom.wear.data.VoiceAudio
import pl.personal.chatloom.wear.demo.DemoScreen
import pl.personal.chatloom.wear.demo.FakeWatchRepository
import pl.personal.chatloom.wear.ui.voice.PlayerEngine
import pl.personal.chatloom.wear.ui.voice.RecorderEngine
import pl.personal.chatloom.wear.ui.voice.VoiceFormat

class FakeRecorder : RecorderEngine {
    var starts = 0
    var stops = 0
    var level = .5f
    var failStart = false
    var failStop = false
    var file: File? = null
    var interrupt: () -> Unit = {}

    override fun start(file: File, format: VoiceFormat, onInterrupted: () -> Unit) {
        check(!failStart)
        starts++
        interrupt = onInterrupted
        file.parentFile?.mkdirs()
        file.writeText("partial")
        this.file = file
    }

    override fun level() = level
    override fun stop(): Boolean {
        stops++
        file?.writeText("complete")
        return !failStop
    }
}

class FakePlayer : PlayerEngine {
    var output = true
    var position = 0L
    override fun hasOutput() = output
    override suspend fun prepare(audio: VoiceAudio, onEnd: () -> Unit, onInterrupted: () -> Unit) = 14_000L
    override fun start() = true
    override fun pause() = Unit
    var released = 0
    override fun release() { released++ }
    override val positionMs get() = position
}

/** The real app over the fake phone, at a fixed moment. */
class UiHarness {
    val zone: ZoneId = ZoneId.of("Europe/Warsaw")
    val clock: Clock = Clock.fixed(Instant.parse("2026-12-23T16:10:00Z"), zone)
    private val folder = Files.createTempDirectory("chatloom").toFile()
    val phone = FakeWatchRepository(clock::millis, folder)
    val recorder = FakeRecorder()
    val player = FakePlayer()
    val app = AppViewModel(Services(phone, clock, player, { recorder }, File(folder, "voice")), SavedStateHandle())
    lateinit var navigation: NavHostController
    var ambient by mutableStateOf(false)

    fun show(rule: ComposeContentTestRule, screen: DemoScreen = DemoScreen.Chats) {
        screen.prepare(phone)
        rule.setContent {
            navigation = rememberSwipeDismissableNavController()
            WearApp(app, navigation = navigation, ambient = ambient)
        }
        rule.waitForIdle()
        rule.runOnIdle { screen.open(app, navigation) }
        rule.waitForIdle()
    }
}
