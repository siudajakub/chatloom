// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import com.github.takahirom.roborazzi.RoborazziOptions
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.ParameterizedRobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import pl.personal.chatloom.wear.demo.DemoScreen

/**
 * Every demo screen on both Galaxy Watch 5 sizes; the ones that carry the most text also in a large font.
 * `SCREENS=Chat,Reply` in the environment limits a run to those.
 */
@RunWith(ParameterizedRobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w198dp-h198dp-round-xhdpi")
class ScreenshotTest(private val screen: String, private val size: Int, private val font: Float) {
    @get:Rule val rule = createComposeRule()

    @Test fun capture() {
        if (size != 198) RuntimeEnvironment.setQualifiers("w${size}dp-h${size}dp-round-xhdpi")
        if (font != 1f) RuntimeEnvironment.setFontScale(font)
        val ui = UiHarness()
        ui.show(rule, DemoScreen.valueOf(screen))
        rule.waitUntil(10_000) { ui.app.images.loading == 0 }
        rule.waitForIdle()
        val name = screen.replace(Regex("(?<=[a-z])(?=[A-Z])"), "-").lowercase()
        // First the placeholder, then the words that take its place.
        if (screen.endsWith("Loading")) {
            rule.mainClock.advanceTimeBy(500)
            save("$name-first")
            rule.mainClock.advanceTimeBy(6_000)
        }
        save(name)
    }

    private fun save(name: String) {
        val suffix = if (font != 1f) "-font${(font * 100).toInt()}" else ""
        rule.onRoot().captureRoboImage(
            "src/test/screenshots/$name-$size$suffix.png",
            roborazziOptions = RoborazziOptions(recordOptions = RoborazziOptions.RecordOptions(applyDeviceCrop = true)),
        )
    }

    companion object {
        private val large = setOf(
            DemoScreen.Chats, DemoScreen.Chat, DemoScreen.ChatGroup, DemoScreen.ChatStates, DemoScreen.ChatLoading, DemoScreen.ChatWaiting,
            DemoScreen.Reply, DemoScreen.ReplyQuote, DemoScreen.ReplyDraft, DemoScreen.ReplyOffline, DemoScreen.ReplySuggestBusy,
            DemoScreen.ReplySuggestions, DemoScreen.ReplySuggestionsLong, DemoScreen.ReplySuggestFailed, DemoScreen.ReplySuggestionReview,
            DemoScreen.VoiceReply, DemoScreen.MessageRefused,
            DemoScreen.MessagePoll, DemoScreen.MessageVoice, DemoScreen.MessageFailed, DemoScreen.Emoji, DemoScreen.Voice, DemoScreen.Actions,
            DemoScreen.Hidden, DemoScreen.NoPhoneApp, DemoScreen.NeedsReview,
        )

        @JvmStatic
        @ParameterizedRobolectricTestRunner.Parameters(name = "{0} {1}dp x{2}")
        fun cases(): List<Array<Any>> = all().filter { wanted.isEmpty() || it[0] in wanted }

        private val wanted = System.getenv("SCREENS").orEmpty().split(',').filter { it.isNotBlank() }

        private fun all(): List<Array<Any>> = DemoScreen.entries.flatMap { listOf(arrayOf<Any>(it.name, 198, 1f), arrayOf<Any>(it.name, 225, 1f)) } +
            large.map { arrayOf<Any>(it.name, 198, 1.3f) }
    }
}
