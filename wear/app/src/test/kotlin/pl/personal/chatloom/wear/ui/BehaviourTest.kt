// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.Manifest
import android.app.Application
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.click
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasScrollToNodeAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.longClick
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import pl.personal.chatloom.wear.Routes
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.demo.DemoScreen
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.voice.PlayPhase

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [35], qualifiers = "w198dp-h198dp-round-xhdpi")
class BehaviourTest {
    @get:Rule val rule = createComposeRule()
    private val ui = UiHarness()
    private val phone get() = ui.phone
    private fun calls(prefix: String) = phone.calls.filter { it.startsWith(prefix) }
    private fun text(value: String) = rule.onNodeWithText(value)
    private fun gone(value: String) = assertEquals(0, rule.onAllNodesWithText(value).fetchSemanticsNodes().size)
    private fun said(value: String) = rule.onNodeWithContentDescription(value)

    /** The list on top; screens below stay composed only during a transition. */
    private fun scrollTo(value: String) = rule.onNode(hasScrollToNodeAction()).performScrollToNode(hasText(value) or hasContentDescription(value))

    /** Two taps faster than any recomposition. */
    private fun SemanticsNodeInteraction.doubleTap() {
        val tap = fetchSemanticsNode().config[SemanticsActions.OnClick].action!!
        rule.runOnUiThread { tap(); tap() }
        rule.waitForIdle()
    }

    private fun incoming(id: String, words: String) = Message(id, "Anna", ts = ui.clock.millis(), kind = "text", text = words, network = "whatsapp", canReply = true)
    /** Long enough on the screen to count as read. First idle: what the test has just changed starts the time. */
    private fun readable() { rule.waitForIdle(); rule.mainClock.advanceTimeBy(2_000); rule.waitForIdle() }

    /** The dialog keeps a silent copy of its content to measure it, which only the merged tree leaves out. */
    private fun confirm() = rule.onNodeWithContentDescription("Confirm", substring = true, ignoreCase = true)

    // --- Sending

    @Test fun `a double tap on a quick reply sends once and returns to the chat`() {
        ui.show(rule, DemoScreen.Reply)
        scrollTo("Send: On my way")
        said("Send: On my way").doubleTap()
        assertEquals(listOf("text p:anna - On my way"), calls("text"))
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        text("Sending…").assertIsDisplayed()
    }

    @Test fun `a double tap on an emoji sends once`() {
        ui.show(rule, DemoScreen.Emoji)
        said("😂").doubleTap()
        assertEquals(listOf("text p:anna - 😂"), calls("text"))
    }

    @Test fun `a draft waits for Send and is gone afterwards`() {
        ui.show(rule, DemoScreen.ReplyDraft)
        assertEquals(emptyList<String>(), calls("text"))
        scrollTo("Send")
        text("Send").doubleTap()
        assertEquals(listOf("text p:anna - I'm running ten minutes late, sorry!"), calls("text"))
        assertNull(ui.app.draft("p:anna"))
    }

    @Test fun `a reply to a message carries its id`() {
        ui.show(rule, DemoScreen.ReplyQuote)
        scrollTo("Send: On my way")
        said("Send: On my way").performClick()
        assertEquals(listOf("text p:anna a3 On my way"), calls("text"))
    }

    @Test fun `a second tap while the watch stores the message changes nothing`() {
        val disk = CompletableDeferred<Unit>()
        phone.holdStore = disk
        ui.show(rule, DemoScreen.ReplyDraft)
        scrollTo("Send")
        text("Send").doubleTap()
        text("Send").performClick()
        assertEquals("not closed before it is stored", "I'm running ten minutes late, sorry!", ui.app.draft("p:anna"))
        rule.runOnIdle { disk.complete(Unit) }
        rule.waitForIdle()
        assertEquals(1, calls("text").size)
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
    }

    @Test fun `a message the watch cannot store stays as a draft`() {
        phone.failStore = true
        ui.show(rule, DemoScreen.ReplyDraft)
        scrollTo("Send")
        text("Send").performClick()
        rule.mainClock.advanceTimeBy(100)
        assertEquals("Not sent. The watch couldn't save it, try again", ui.app.notice?.text)
        assertEquals("I'm running ten minutes late, sorry!", ui.app.draft("p:anna"))
        text("I'm running ten minutes late, sorry!").assertExists()
        phone.failStore = false
        text("Send").performClick()
        rule.waitForIdle()
        assertEquals(1, calls("text").size)
        assertNull(ui.app.draft("p:anna"))
    }

    @Test fun `a message deleted on the phone leaves without a word`() {
        ui.show(rule, DemoScreen.Reply)
        scrollTo("Send: On my way")
        said("Send: On my way").performClick()
        rule.waitForIdle()
        val pending = phone.threadState("p:anna").value.value!!.messages.last().id
        rule.runOnIdle { ui.navigation.navigate(Routes.message("p:anna", pending)) }
        rule.waitForIdle()
        rule.runOnIdle { phone.cancel("p:anna") }
        rule.waitForIdle()
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        gone("On my way")
        gone("New")
        assertNull(ui.app.notice)
    }

    @Test fun `retry asks once with the same message`() {
        ui.show(rule, DemoScreen.ChatStates)
        text("Not sent").assertIsDisplayed()
        text("Not sent").doubleTap()
        assertEquals(listOf("retry r:leo l4"), calls("retry"))
        assertEquals(emptyList<String>(), calls("text"))
    }

    // --- Reading

    @Test fun `opening a chat marks its newest message as read once`() {
        ui.show(rule, DemoScreen.Chat)
        readable()
        assertEquals(listOf("read p:anna a9"), calls("read"))
        readable()
        assertEquals(1, calls("read").size)
    }

    @Test fun `nothing is read in ambient mode, and then it is`() {
        ui.ambient = true
        ui.show(rule, DemoScreen.Chat)
        readable()
        assertEquals(emptyList<String>(), calls("read"))
        ui.ambient = false
        readable()
        assertEquals(listOf("read p:anna a9"), calls("read"))
    }

    @Test fun `a cached copy is not marked as read`() {
        phone.threadState("p:anna").value = phone.threadState("p:anna").value.copy(stale = true)
        ui.show(rule, DemoScreen.Chat)
        readable()
        assertEquals(emptyList<String>(), calls("read"))
    }

    @Test fun `a message below the screen is neither read nor scrolled to`() {
        ui.show(rule, DemoScreen.Chat)
        readable()
        rule.onNodeWithTag("conversation").performTouchInput { swipeDown(startY = 40f, endY = 320f, durationMillis = 400) }
        rule.waitForIdle()
        val anchor = text("Great, I'll be there before six")
        val before = anchor.getUnclippedBoundsInRoot().top
        rule.runOnIdle { phone.receive("p:anna", incoming("a10", "Bring an umbrella")) }
        readable()
        assertEquals(before.value, anchor.getUnclippedBoundsInRoot().top.value, 1f)
        assertEquals(listOf("read p:anna a9"), calls("read"))
        text("New").performClick()
        readable()
        text("Bring an umbrella").assertIsDisplayed()
        assertEquals(listOf("read p:anna a9", "read p:anna a10"), calls("read"))
    }

    @Test fun `at the end a new message comes into view`() {
        ui.show(rule, DemoScreen.Chat)
        readable()
        rule.runOnIdle { phone.receive("p:anna", incoming("a10", "Bring an umbrella")) }
        readable()
        text("Bring an umbrella").assertIsDisplayed()
        assertEquals("read p:anna a10", calls("read").last())
    }

    @Test fun `older messages load at the top without moving the page`() {
        ui.show(rule, DemoScreen.Chat)
        assertEquals("not before the reader gets there", emptyList<String>(), calls("older"))
        rule.mainClock.autoAdvance = false
        val list = rule.onNodeWithTag("conversation")
        var tries = 0
        while (calls("older").isEmpty() && tries++ < 20) {
            list.performTouchInput { swipeDown(startY = 60f, endY = 300f, durationMillis = 300) }
            repeat(4) { rule.mainClock.advanceTimeByFrame() }
        }
        rule.mainClock.autoAdvance = true
        rule.waitForIdle()
        assertEquals(listOf("older p:anna"), calls("older"))
        val anchor = text("Yes! Two seats in row 7")
        anchor.assertIsDisplayed()
    }

    @Test fun `prepending a page keeps every visible row in place`() {
        phone.failWith = Failure.Timeout
        ui.show(rule, DemoScreen.Chat)
        repeat(8) { rule.onNodeWithTag("conversation").performTouchInput { swipeDown(startY = 60f, endY = 300f) }; rule.waitForIdle() }
        text("Try again").assertIsDisplayed()
        val anchor = text("Yes! Two seats in row 7")
        val before = anchor.getUnclippedBoundsInRoot().top
        phone.failWith = null
        text("Try again").performClick()
        rule.waitForIdle()
        assertEquals(before.value, anchor.getUnclippedBoundsInRoot().top.value, 1f)
        assertTrue(phone.threadState("p:anna").value.value!!.messages.size > 9)
    }

    // --- States

    @Test fun `hidden content leaves the screen at once`() {
        ui.show(rule, DemoScreen.Chat)
        rule.runOnIdle { phone.block(null, hidden = true) }
        rule.waitForIdle()
        text("Set a screen lock on this watch to read chats here.").assertIsDisplayed()
        gone("See you at six by the main entrance")
        assertTrue(ui.app.known.isEmpty())
    }

    @Test fun `an open photo goes with the content`() {
        ui.show(rule, DemoScreen.Image)
        rule.waitUntil(10_000) { ui.app.images.cached("photo:cabin", 480) != null }
        said("Photo").assertExists()
        rule.runOnIdle { phone.block(null, hidden = true) }
        rule.waitForIdle()
        assertEquals(0, rule.onAllNodesWithContentDescription("Photo").fetchSemanticsNodes().size)
        assertNull(ui.app.images.cached("photo:cabin", 480))
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    @Test fun `drafts and quotes go with the content`() {
        ui.show(rule, DemoScreen.ReplyDraft)
        rule.runOnIdle { phone.block(null, hidden = true) }
        rule.waitForIdle()
        gone("I'm running ten minutes late, sorry!")
        assertNull(ui.app.draft("p:anna"))
    }

    @Test fun `playback stops when the phone signs out`() {
        ui.show(rule, DemoScreen.MessageVoice)
        said("Play voice message").performClick()
        rule.waitUntil(10_000) { ui.app.player.state.value.phase == PlayPhase.Playing }
        rule.runOnIdle { phone.block(Failure.SignedOut) }
        rule.waitForIdle()
        assertEquals(PlayPhase.Idle, ui.app.player.state.value.phase)
        assertTrue(ui.player.released > 0)
        text("Sign in to ChatLoom on your phone.").assertIsDisplayed()
    }

    @Test fun `any refused action closes the content, a fresh list opens it again`() {
        phone.failWith = Failure.SignedOut
        ui.show(rule, DemoScreen.Actions)
        scrollTo("Unpin")
        text("Unpin").performClick()
        rule.waitForIdle()
        text("Sign in to ChatLoom on your phone.").assertIsDisplayed()
        phone.failWith = null
        rule.runOnIdle { phone.unblock() }
        rule.waitForIdle()
        gone("Sign in to ChatLoom on your phone.")
        rule.onNode(hasContentDescription("Anna Nowak", substring = true)).assertExists()
    }

    @Test fun `content taken back without a reason closes the chat too`() {
        ui.show(rule, DemoScreen.Message)
        rule.runOnIdle { phone.threadState("p:anna").value = Loaded(null) }
        rule.waitForIdle()
        gone("See you at six by the main entrance")
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    @Test fun `a sleeping phone gets time before the watch explains the wait`() {
        ui.show(rule, DemoScreen.ChatLoading)
        gone(WakingPhone)
        rule.mainClock.advanceTimeBy(5_500)
        rule.waitForIdle()
        text(WakingPhone).assertIsDisplayed()
        gone("Couldn't load")
    }

    @Test fun `cached chats stay usable without the phone`() {
        ui.show(rule, DemoScreen.ChatsOffline)
        said("Phone not connected").assertExists()
        rule.onNode(hasContentDescription("Anna Nowak", substring = true)).performClick()
        text("Reply").performClick()
        text("Sends when your phone is back").assertIsDisplayed()
    }

    @Test fun `switching the watch off hides even cached chats`() {
        ui.show(rule)
        rule.runOnIdle { phone.inboxes.values.forEach { it.value = it.value.copy(error = Failure.Disabled) } }
        text("Watch access is off").assertIsDisplayed()
    }

    @Test fun `ambient covers the conversation`() {
        ui.show(rule, DemoScreen.Chat)
        ui.ambient = true
        rule.waitForIdle()
        gone("See you at six by the main entrance")
    }

    // --- Chat list

    @Test fun `the next page loads near the end and a failure waits for a tap`() {
        phone.failWith = Failure.Timeout
        ui.show(rule)
        assertEquals(1, runCatching { scrollTo("Couldn't load more"); calls("more").size }.getOrDefault(0))
        phone.failWith = null
        text("Couldn't load more").performClick()
        rule.waitForIdle()
        assertEquals(2, calls("more").size)
        scrollTo("Ada, Signal, See you then!, 26 Nov, 17:10")
    }

    @Test fun `a long press opens the options and Mark as read passes no message`() {
        ui.show(rule)
        rule.onNode(hasContentDescription("Anna Nowak", substring = true)).performTouchInput { longClick() }
        rule.waitForIdle()
        text("Mark as read").performClick()
        rule.waitForIdle()
        assertEquals(listOf("read p:anna null"), calls("read"))
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    // --- Actions

    @Test fun `mute until tomorrow`() {
        ui.show(rule, DemoScreen.Mute)
        scrollTo("Until tomorrow 08:00")
        text("Until tomorrow 08:00").doubleTap()
        assertEquals(listOf("mute p:anna true ${java.time.Instant.parse("2026-12-24T07:00:00Z").toEpochMilli()}"), calls("mute"))
    }

    @Test fun `archiving needs a second yes`() {
        ui.show(rule, DemoScreen.Actions)
        scrollTo("Archive")
        text("Archive").performClick()
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("archive"))
        rule.onNode(hasText("Archive Anna Nowak?")).assertExists()
        confirm().performClick()
        rule.waitForIdle()
        assertEquals(listOf("archive p:anna true"), calls("archive"))
    }

    @Test fun `a failed action says why`() {
        phone.failWith = Failure.PhoneUnreachable
        ui.show(rule, DemoScreen.Actions)
        scrollTo("Unpin")
        text("Unpin").performClick()
        rule.mainClock.advanceTimeBy(100)
        text("Couldn't unpin. Phone not connected").assertExists()
    }

    @Test fun `a double tap closes one screen, not two`() {
        ui.show(rule, DemoScreen.Chat)
        rule.runOnIdle { ui.navigation.navigate(Routes.actions("p:anna")) }
        rule.waitForIdle()
        scrollTo("Unpin")
        text("Unpin").doubleTap()
        assertEquals(listOf("pin p:anna false"), calls("pin"))
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)

        rule.runOnIdle { ui.navigation.navigate(Routes.actions("p:anna")); ui.navigation.navigate(Routes.remind("p:anna")) }
        rule.waitForIdle()
        scrollTo("In 1 hour")
        text("In 1 hour").doubleTap()
        assertEquals(1, calls("remind").size)
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
    }

    @Test fun `times follow the twelve hour setting too`() {
        ui.show(rule, DemoScreen.Mute, hours24 = false)
        scrollTo("Until tomorrow 8:00 AM")
    }

    // --- One message

    @Test fun `an unsent message offers another try and no reactions`() {
        ui.show(rule, DemoScreen.MessageFailed)
        text("Try again").assertIsDisplayed()
        assertEquals(0, rule.onAllNodesWithContentDescription("More reactions").fetchSemanticsNodes().size)
        gone("Reply")
        text("Try again").doubleTap()
        assertEquals(listOf("retry r:leo l4"), calls("retry"))
    }

    @Test fun `a vote is chosen, confirmed and sent once`() {
        ui.show(rule, DemoScreen.MessagePoll)
        scrollTo("Vote")
        text("Vote").assertIsNotEnabled()
        scrollTo("Saturday 7:00")
        text("Saturday 7:00").performClick()
        scrollTo("Vote")
        text("Vote").performClick()
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("vote"))
        rule.onNode(hasText("Vote for Saturday 7:00?")).assertExists()
        confirm().doubleTapParent()
        assertEquals(listOf("vote t5 o3"), calls("vote"))
    }

    private fun SemanticsNodeInteraction.doubleTapParent() {
        performTouchInput { click(); click() }
        rule.waitForIdle()
    }

    @Test fun `an own reaction is taken back`() {
        ui.show(rule, DemoScreen.Reactions)
        said("👍, yours").performClick()
        rule.waitForIdle()
        assertEquals(listOf("react a8 👍 true"), calls("react"))
    }

    @Test fun `transcribing is asked for once`() {
        ui.show(rule, DemoScreen.MessageTranscribe)
        scrollTo("Transcribe")
        text("Transcribe").doubleTap()
        assertEquals(listOf("transcribe m7"), calls("transcribe"))
    }

    // --- Voice

    @Test fun `without the microphone the screen explains itself`() {
        ui.show(rule, DemoScreen.Voice)
        said("Start recording").performClick()
        assertEquals("asks before it records", 0, ui.recorder.starts)
    }

    @Test fun `a recording is sent once, and leaving sends nothing`() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
        ui.show(rule, DemoScreen.Voice)
        said("Start recording").performClick()
        assertEquals(1, ui.recorder.starts)
        org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(4))
        ui.ambient = true
        rule.waitForIdle()
        assertEquals("dimming stops the microphone", 1, ui.recorder.stops)
        ui.ambient = false
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("voice"))
        said("Send voice message").doubleTap()
        assertEquals(1, calls("voice").size)
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
    }

    private fun record() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
        ui.show(rule, DemoScreen.Voice)
        said("Start recording").performClick()
        org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(4))
    }

    @Test fun `a running recording is stopped and deleted with the content`() {
        record()
        rule.runOnIdle { phone.block(null, hidden = true) }
        rule.waitForIdle()
        assertEquals(1, ui.recorder.stops)
        assertEquals(false, ui.recorder.file!!.exists())
        assertEquals(emptyList<String>(), calls("voice"))
    }

    @Test fun `a recording the watch cannot store stays on the screen`() {
        record()
        phone.failStore = true
        said("Stop recording").performClick()
        rule.waitForIdle()
        said("Send voice message").performClick()
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("voice"))
        assertTrue(ui.recorder.file!!.exists())
        phone.failStore = false
        said("Send voice message").performClick()
        rule.waitForIdle()
        assertEquals(1, calls("voice").size)
    }
}
