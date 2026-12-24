// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.app.Activity
import android.app.RemoteInput
import android.content.Intent
import android.os.Bundle
import android.os.Looper
import android.speech.RecognizerIntent
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.ActivityResultRegistryOwner
import androidx.activity.result.contract.ActivityResultContract
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.ComposeContentTestRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.core.app.ActivityOptionsCompat
import androidx.lifecycle.SavedStateHandle
import androidx.navigation.NavHostController
import androidx.wear.compose.navigation.rememberSwipeDismissableNavController
import java.io.File
import java.nio.file.Files
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowSettings
import pl.personal.chatloom.wear.WearApp
import pl.personal.chatloom.wear.data.VoiceAudio
import pl.personal.chatloom.wear.demo.DemoScreen
import pl.personal.chatloom.wear.demo.FakeWatchRepository
import pl.personal.chatloom.wear.ui.components.Ambient
import pl.personal.chatloom.wear.ui.components.InputKey
import pl.personal.chatloom.wear.ui.voice.PlayerEngine
import pl.personal.chatloom.wear.ui.voice.RecorderEngine
import pl.personal.chatloom.wear.ui.voice.VoiceFormat
import pl.personal.chatloom.wear.ui.voice.Volume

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
    var level: Int? = 8
    override fun volume() = level?.let { Volume(it, 15) }
    override fun turnVolume(louder: Boolean) { level = level?.let { (it + if (louder) 1 else -1).coerceIn(0, 15) } }
    var speed = 1f
    override fun setSpeed(speed: Float) = true.also { this.speed = speed }
    override var chosenSpeed: Float? = null
}

/** What reaches the motor. */
class FakeHaptics : HapticFeedback {
    val felt = ArrayList<HapticFeedbackType>()
    override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) { felt += hapticFeedbackType }
}

/** Answers the watch's keyboard and its dictation with [text], or with nothing, as when the user goes back. */
class FakeKeyboard(var text: String?) : ActivityResultRegistryOwner {
    val asked = ArrayList<String?>()
    override val activityResultRegistry = object : ActivityResultRegistry() {
        override fun <I, O> onLaunch(requestCode: Int, contract: ActivityResultContract<I, O>, input: I, options: ActivityOptionsCompat?) {
            val intent = input as Intent
            asked += intent.action
            val answer = Intent().apply {
                if (intent.action == RecognizerIntent.ACTION_RECOGNIZE_SPEECH) {
                    putStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS, arrayListOf(text))
                } else {
                    RemoteInput.addResultsToIntent(arrayOf(RemoteInput.Builder(InputKey).build()), this, Bundle().apply { putCharSequence(InputKey, text) })
                }
            }
            dispatchResult(requestCode, if (text == null) Activity.RESULT_CANCELED else Activity.RESULT_OK, answer.takeIf { text != null })
        }
    }
}

/** Stands still until a test moves it. */
class TestClock(private var now: Instant, private val place: ZoneId) : Clock() {
    fun advance(by: Duration) { now = now.plus(by) }
    override fun instant(): Instant = now
    override fun getZone(): ZoneId = place
    override fun withZone(zone: ZoneId): Clock = TestClock(now, zone)
}

/** The real app over the fake phone, at a fixed moment. */
class UiHarness {
    val zone: ZoneId = ZoneId.of("Europe/Warsaw")
    val clock = TestClock(Instant.parse("2026-12-23T16:10:00Z"), zone)
    private val folder = Files.createTempDirectory("chatloom").toFile()
    val phone = FakeWatchRepository(clock::millis, folder)
    val recorder = FakeRecorder()
    val player = FakePlayer()
    val haptics = FakeHaptics()
    val app = AppViewModel(Services(phone, clock, player, { recorder }, File(folder, "voice")), SavedStateHandle())
    lateinit var navigation: NavHostController
    var ambient by mutableStateOf(false)
    var keyboard: FakeKeyboard? = null

    /** Ids of the rows as they are composed, again and again if need be. */
    val composed = ArrayList<String>()
    private val probe: (String) -> Unit = { composed += it }

    fun show(rule: ComposeContentTestRule, screen: DemoScreen = DemoScreen.Chats, hours24: Boolean = true) {
        ShadowSettings.set24HourTimeFormat(hours24)
        screen.prepare(phone)
        rule.setContent {
            navigation = rememberSwipeDismissableNavController()
            val content = @Composable {
                CompositionLocalProvider(LocalProbe provides probe, LocalHapticFeedback provides haptics) { WearApp(app, navigation = navigation, ambient = Ambient(ambient)) }
            }
            // Only for a test that enters something; the others keep the activity's own.
            if (keyboard == null) content() else CompositionLocalProvider(LocalActivityResultRegistryOwner provides keyboard!!, content = content)
        }
        rule.waitForIdle()
        rule.runOnIdle { screen.open(app, navigation) }
        rule.waitForIdle()
        screen.taps.forEach { words ->
            rule.onNode(hasScrollToNodeAction()).performScrollToNode(hasText(words))
            rule.onNodeWithText(words).performClick()
            rule.waitForIdle()
        }
    }

    /**
     * Time for everything that waits. Effects of the composition (the minute, a notice) run on the test's
     * own clock, the player and the end of a subscription on the main looper; a watch has one time for both.
     */
    fun pass(rule: ComposeContentTestRule, time: Duration) {
        rule.waitForIdle()
        clock.advance(time)
        rule.mainClock.advanceTimeBy(time.toMillis())
        shadowOf(Looper.getMainLooper()).idleFor(time)
        rule.waitForIdle()
    }
}
