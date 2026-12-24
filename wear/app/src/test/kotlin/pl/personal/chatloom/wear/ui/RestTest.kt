// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.wear.compose.material3.Text
import java.time.Duration
import kotlinx.coroutines.flow.update
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.demo.DemoScreen
import pl.personal.chatloom.wear.ui.components.SkeletonAfterMs
import pl.personal.chatloom.wear.ui.components.rememberWaited
import pl.personal.chatloom.wear.ui.components.rowScale
import pl.personal.chatloom.wear.ui.voice.PlayPhase

/** What costs battery: composing what has not changed, and working for a screen nobody looks at. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w198dp-h198dp-round-xhdpi")
class RestTest {
    @get:Rule val rule = createComposeRule()
    private val ui = UiHarness()
    private val phone get() = ui.phone
    private val inbox get() = phone.inboxes.getValue(InboxFilter.Main)
    private val thread get() = phone.threadState("p:anna")

    @Test fun `a minute composes no chat row, only its age`() {
        ui.show(rule)
        assertTrue(ui.composed.contains("p:anna"))
        rule.onNodeWithText("3m", useUnmergedTree = true).assertExists()
        ui.composed.clear()
        ui.pass(rule, Duration.ofMinutes(1))
        rule.onNodeWithText("4m", useUnmergedTree = true).assertExists()
        assertEquals(emptyList<String>(), ui.composed)
    }

    @Test fun `ages are right at once when the watch wakes`() {
        ui.show(rule)
        ui.ambient = true
        ui.pass(rule, Duration.ofMinutes(5))
        ui.ambient = false
        rule.waitForIdle()
        rule.onNodeWithText("8m", useUnmergedTree = true).assertExists()
    }

    @Test fun `a changed chat composes its own row only`() {
        ui.show(rule)
        ui.composed.clear()
        rule.runOnIdle {
            inbox.update { it.copy(value = it.value!!.copy(chats = it.value!!.chats.map { chat -> if (chat.id == "p:anna") chat.copy(preview = "Changed") else chat.copy() })) }
        }
        rule.waitForIdle()
        assertEquals(setOf("p:anna"), ui.composed.toSet())
    }

    @Test fun `a minute and a scroll compose no message again`() {
        ui.show(rule, DemoScreen.Chat)
        // The mark as read changes the thread once more.
        rule.mainClock.advanceTimeBy(2_000)
        rule.waitForIdle()
        val shown = ui.composed.toSet()
        assertTrue(shown.contains("a9"))
        ui.composed.clear()
        ui.pass(rule, Duration.ofMinutes(1))
        assertEquals(emptyList<String>(), ui.composed)
        rule.onNodeWithTag("conversation").performTouchInput { swipeDown(startY = 150f, endY = 230f, durationMillis = 400) }
        rule.waitForIdle()
        assertEquals(emptySet<String>(), ui.composed.toSet() intersect shown)
    }

    @Test fun `the dimmed watch stops asking, and shows what is new when it wakes`() {
        ui.show(rule, DemoScreen.Chat)
        assertTrue(thread.subscriptionCount.value > 0)
        ui.ambient = true
        // The view models keep their source for three seconds, so that a turned screen loads nothing.
        ui.pass(rule, Duration.ofSeconds(4))
        assertEquals(0, thread.subscriptionCount.value)
        assertEquals(0, inbox.subscriptionCount.value)
        rule.runOnIdle { phone.receive("p:anna", Message("a10", "Anna", ts = ui.clock.millis(), kind = "text", text = "Bring an umbrella", network = "whatsapp")) }
        ui.ambient = false
        rule.waitForIdle()
        assertTrue(thread.subscriptionCount.value > 0)
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        rule.onNodeWithText("Bring an umbrella").assertIsDisplayed()
    }

    @Test fun `the reader's place survives the dimmed screen`() {
        ui.show(rule, DemoScreen.Chat)
        rule.onNodeWithTag("conversation").performTouchInput { swipeDown(startY = 40f, endY = 320f, durationMillis = 400) }
        rule.waitForIdle()
        val anchor = rule.onNodeWithText("Great, I'll be there before six")
        val before = anchor.fetchSemanticsNode().positionInRoot
        ui.ambient = true
        ui.pass(rule, Duration.ofSeconds(4))
        ui.ambient = false
        rule.waitForIdle()
        assertEquals(before, anchor.fetchSemanticsNode().positionInRoot)
    }

    @Test fun `sound goes on under the dimmed screen, its position is not read`() {
        ui.show(rule, DemoScreen.MessageVoice)
        rule.onNodeWithContentDescription("Play voice message").performClick()
        rule.waitUntil(10_000) { ui.app.player.state.value.phase == PlayPhase.Playing }
        ui.ambient = true
        rule.waitForIdle()
        ui.player.position = 5_000
        ui.pass(rule, Duration.ofSeconds(2))
        assertEquals(PlayPhase.Playing, ui.app.player.state.value.phase)
        assertTrue(ui.app.player.state.value.positionMs < 5_000)
        ui.ambient = false
        ui.pass(rule, Duration.ofSeconds(1))
        assertEquals(5_000L, ui.app.player.state.value.positionMs)
    }

    @Test fun `the splash ends with the first list, or with the reason there is none`() {
        ui.show(rule, DemoScreen.ChatsLoading)
        assertFalse(ui.app.ready)
        rule.runOnIdle { phone.unblock() }
        rule.waitForIdle()
        assertTrue(ui.app.ready)
    }

    @Test fun `a placeholder comes only after a wait`() {
        rule.mainClock.autoAdvance = false
        rule.setContent { Text(if (rememberWaited(true, SkeletonAfterMs)) "placeholder" else "nothing yet") }
        rule.mainClock.advanceTimeBy(100)
        rule.onNodeWithText("nothing yet").assertExists()
        rule.mainClock.advanceTimeBy(400)
        rule.onNodeWithText("placeholder").assertExists()
    }

    @Test fun `low memory drops decoded pictures`() {
        ui.show(rule, DemoScreen.Image)
        rule.waitUntil(10_000) { ui.app.images.cached("photo:cabin", 480) != null }
        val generation = ui.app.images.generation
        rule.runOnIdle { ui.app.images.trim() }
        assertNull(ui.app.images.cached("photo:cabin", 480))
        assertEquals("the picture on the screen stays", generation, ui.app.images.generation)
        rule.onNodeWithContentDescription("Photo").assertExists()
    }

    @Test fun `rows shrink towards the edge and never in the middle`() {
        assertEquals(1f, rowScale(.36f, .64f), 0f)
        assertEquals("taller than the screen", 1f, rowScale(-.5f, 1.5f), 0f)
        val down = listOf(.6f, .7f, .8f, .9f, 1f).map { rowScale(it, it + .28f) }
        assertEquals(down.sortedDescending(), down)
        assertTrue(down.last() < 1f)
        assertEquals("the next row stays readable", .8f, listOf(.6f, .75f, .9f, 1.2f).minOf { rowScale(it, it + .28f) }, 0f)
        assertEquals("the same above and below", rowScale(.72f, 1f), rowScale(0f, .28f), .001f)
    }
}
