// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.Manifest
import android.app.Application
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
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
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performRotaryScrollInput
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.swipeRight
import androidx.lifecycle.SavedStateHandle
import androidx.test.core.app.ApplicationProvider
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.update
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
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.demo.DemoScreen
import pl.personal.chatloom.wear.ui.chat.Target
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.voice.PlayPhase
import pl.personal.chatloom.wear.ui.voice.VoiceFormat
import pl.personal.chatloom.wear.ui.voice.VoiceViewModel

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

    // --- Suggested replies

    private val replyRoute = "reply/{id}?to={to}"
    private fun suggested(value: String) = said("Suggestion: $value")
    private fun notSuggested(value: String) = assertEquals(0, rule.onAllNodesWithContentDescription("Suggestion: $value").fetchSemanticsNodes().size)

    /** Longer than the pause that tells a second tap from a double tap. */
    private fun pause() = org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(1))

    @Test fun `an older phone app offers no suggestions`() {
        phone.hello.update { it.copy(suggestions = false) }
        ui.show(rule, DemoScreen.Reply)
        scrollTo("Send: On my way")
        gone("Suggest replies")
    }

    @Test fun `a chat without suggestions has no button for them`() {
        phone.threadState("p:anna").update { it.copy(value = it.value!!.let { thread -> thread.copy(chat = thread.chat.copy(suggest = false)) }) }
        ui.show(rule, DemoScreen.Reply)
        scrollTo("Send: On my way")
        gone("Suggest replies")
    }

    @Test fun `suggestions are asked for once, tick once and send nothing`() {
        ui.show(rule, DemoScreen.Reply)
        assertEquals("only on a tap", emptyList<String>(), calls("suggest"))
        scrollTo("Suggest replies")
        text("Suggest replies").doubleTap()
        assertEquals(listOf("suggest p:anna -"), calls("suggest"))
        phone.data.suggestions.forEach { scrollTo("Suggestion: $it"); suggested(it).assertExists() }
        gone("Suggest replies")
        assertEquals(emptyList<String>(), calls("text"))
        assertEquals(listOf(HapticFeedbackType.TextHandleMove), ui.haptics.felt)
        scrollTo("Send: On my way")
    }

    @Test fun `suggestions for a message carry its id`() {
        ui.show(rule, DemoScreen.ReplyQuote)
        scrollTo("Suggest replies")
        text("Suggest replies").performClick()
        rule.waitForIdle()
        assertEquals(listOf("suggest p:anna a3"), calls("suggest"))
    }

    @Test fun `while the phone thinks the button says so and takes no second tap`() {
        ui.show(rule, DemoScreen.ReplySuggestBusy)
        text("Thinking…").assertIsNotEnabled()
        assertEquals(emptyList<HapticFeedbackType>(), ui.haptics.felt)
        rule.runOnIdle { phone.holdSuggest!!.complete(Unit) }
        rule.waitForIdle()
        gone("Thinking…")
        scrollTo("Suggestion: Great, see you there")
        assertEquals(1, calls("suggest").size)
        assertEquals(listOf(HapticFeedbackType.TextHandleMove), ui.haptics.felt)
    }

    @Test fun `a suggestion is reviewed before it is sent, and a swipe back keeps no draft`() {
        ui.show(rule, DemoScreen.ReplySuggestionReview)
        assertEquals("suggestion/{id}?to={to}", ui.navigation.currentDestination?.route)
        assertEquals(emptyList<String>(), calls("text"))
        assertNull(ui.app.draft("p:anna"))

        rule.onRoot().performTouchInput { swipeRight(startX = 5f, endX = 380f, durationMillis = 200) }
        rule.waitForIdle()
        assertEquals(replyRoute, ui.navigation.currentDestination?.route)
        assertNull(ui.app.draft("p:anna"))
        assertEquals("nothing is asked again", 1, calls("suggest").size)

        scrollTo("Suggestion: Great, see you there")
        suggested("Great, see you there").performClick()
        rule.waitForIdle()
        ui.haptics.felt.clear()
        scrollTo("Send")
        text("Send").doubleTap()
        assertEquals(listOf("text p:anna - Great, see you there"), calls("text"))
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        assertEquals(listOf(HapticFeedbackType.Confirm), ui.haptics.felt)
    }

    @Test fun `a suggestion written anew becomes the user's own draft`() {
        ui.keyboard = FakeKeyboard("Ten minutes late")
        ui.show(rule, DemoScreen.ReplySuggestionReview)
        scrollTo("Write again")
        text("Write again").performClick()
        rule.waitForIdle()
        assertEquals(replyRoute, ui.navigation.currentDestination?.route)
        text("Ten minutes late").assertExists()
        assertEquals("Ten minutes late", ui.app.draft("p:anna"))
        assertEquals(emptyList<String>(), calls("text"))
    }

    @Test fun `More asks for other ones`() {
        ui.show(rule, DemoScreen.ReplySuggestions)
        pause()
        scrollTo("More")
        text("More").performClick()
        rule.waitForIdle()
        assertEquals(listOf("suggest p:anna -", "suggest p:anna - not ${phone.data.suggestions.joinToString("|")}"), calls("suggest"))
        scrollTo("Suggestion: Can't wait!")
        notSuggested("Great, see you there")
    }

    @Test fun `a failure says why and waits for a tap`() {
        ui.show(rule, DemoScreen.ReplySuggestFailed)
        text("No answer in time").assertExists()
        assertNull("in its place, not over the screen", ui.app.notice)
        assertEquals(emptyList<HapticFeedbackType>(), ui.haptics.felt)
        ui.pass(rule, java.time.Duration.ofMinutes(2))
        assertEquals(1, calls("suggest").size)
        phone.failWith = null
        pause()
        scrollTo("Try again")
        text("Try again").performClick()
        rule.waitForIdle()
        assertEquals(2, calls("suggest").size)
        scrollTo("Suggestion: Great, see you there")
    }

    @Test fun `a new message makes suggestions out of date`() {
        ui.show(rule, DemoScreen.ReplySuggestions)
        rule.runOnIdle { phone.receive("p:anna", incoming("a10", "Change of plan")) }
        rule.waitForIdle()
        scrollTo("Suggest replies")
        notSuggested("Great, see you there")
        assertEquals(1, calls("suggest").size)
    }

    @Test fun `an answer that comes after a new message is not shown`() {
        ui.show(rule, DemoScreen.ReplySuggestBusy)
        rule.runOnIdle { phone.receive("p:anna", incoming("a10", "Change of plan")) }
        rule.runOnIdle { phone.holdSuggest!!.complete(Unit) }
        rule.waitForIdle()
        scrollTo("Suggest replies")
        notSuggested("Great, see you there")
        assertEquals(emptyList<HapticFeedbackType>(), ui.haptics.felt)
    }

    @Test fun `without the phone nothing can be suggested`() {
        ui.show(rule, DemoScreen.ReplyOffline)
        scrollTo("Suggest replies")
        text("Suggest replies").assertIsNotEnabled()
        text("Needs your phone").assertExists()
    }

    @Test fun `suggestions go with the content`() {
        ui.show(rule, DemoScreen.ReplySuggestionReview)
        rule.runOnIdle { phone.block(null, hidden = true) }
        rule.waitForIdle()
        gone("I might be five minutes late")
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    @Test fun `a refusal because of the lock closes the content`() {
        ui.show(rule, DemoScreen.Reply)
        phone.failWith = Failure.ContentHidden
        scrollTo("Suggest replies")
        text("Suggest replies").performClick()
        rule.waitForIdle()
        assertEquals(Failure.ContentHidden, ui.app.closed)
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    // --- Merged chats, and what waits or cannot go

    /** The phone now chooses [network] for a new message. */
    private fun chooses(network: String, route: String, voice: String) {
        phone.threadState("p:anna").update { it.copy(value = it.value!!.let { thread -> thread.copy(chat = thread.chat.copy(sendVia = network, route = route, voice = voice)) }) }
        rule.waitForIdle()
    }

    /** Messenger by default; the message to answer came over WhatsApp. */
    private fun merged(voice: String?) = phone.threadState("p:anna").update { loaded ->
        loaded.copy(value = loaded.value!!.let { thread ->
            thread.copy(
                chat = thread.chat.copy(sendVia = "messenger", route = "!m", voice = "aac"),
                messages = thread.messages.map { if (it.id == "a3") it.copy(voice = voice) else it },
            )
        })
    }

    @Test fun `a voice reply keeps its message, network and format`() {
        merged(voice = "opus")
        allowMicrophone()
        ui.show(rule, DemoScreen.ReplyQuote)
        text("via WhatsApp").assertExists()
        gone("via Messenger")
        said("Record a voice message").performClick()
        rule.waitForIdle()
        text("Record for WhatsApp").assertExists()
        said("Replying to Anna: Are we still on for today?, via WhatsApp").assertExists()
        said("Start recording").performClick()
        org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(4))
        said("Stop recording").performClick()
        rule.waitForIdle()
        said("Send voice message").doubleTap()
        assertEquals(listOf("voice p:anna a3 ogg"), calls("voice"))
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
    }

    @Test fun `a new voice message in the same chat goes its usual way`() {
        merged(voice = "opus")
        allowMicrophone()
        ui.show(rule, DemoScreen.Reply)
        text("via Messenger").assertExists()
        said("Record a voice message").performClick()
        rule.waitForIdle()
        text("Record for Messenger").assertExists()
        said("Start recording").performClick()
        assertEquals("m4a", ui.recorder.file!!.extension)
        assertNull(ui.navigation.currentBackStackEntry?.arguments?.getString("to"))
    }

    @Test fun `the network the user reads is the one the text goes to`() {
        merged(voice = "opus")
        ui.show(rule, DemoScreen.Reply)
        text("via Messenger").assertExists()
        chooses("whatsapp", "!w", "opus")
        text("via WhatsApp").assertExists()
        gone("via Messenger")
        scrollTo("Send: On my way")
        said("Send: On my way").performClick()
        assertEquals(listOf("text p:anna - On my way via !w"), calls("text"))
    }

    @Test fun `a draft follows the network until it is sent`() {
        merged(voice = "opus")
        ui.show(rule, DemoScreen.ReplyDraft)
        text("via Messenger").assertExists()
        chooses("whatsapp", "!w", "opus")
        text("via WhatsApp").assertExists()
        scrollTo("Send")
        text("Send").performClick()
        rule.waitForIdle()
        assertEquals(listOf("text p:anna - I'm running ten minutes late, sorry! via !w"), calls("text"))
    }

    @Test fun `an emoji goes to the network named before the emoji were shown`() {
        merged(voice = "opus")
        ui.show(rule, DemoScreen.Reply)
        text("via Messenger").assertExists()
        said("Send an emoji").performClick()
        rule.waitForIdle()
        chooses("whatsapp", "!w", "opus")
        said("😂").performClick()
        assertEquals(listOf("text p:anna - 😂 via !m"), calls("text"))
    }

    @Test fun `a recording stays with the network it was started for`() {
        merged(voice = "opus")
        allowMicrophone()
        ui.show(rule, DemoScreen.Voice)
        text("Record for Messenger").assertExists()
        chooses("whatsapp", "!w", "opus")
        text("Record for WhatsApp").assertExists()
        said("Start recording").performClick()
        org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(4))
        chooses("messenger", "!m", "aac")
        said("Stop recording").performClick()
        rule.waitForIdle()
        said("via WhatsApp").assertExists()
        said("Send voice message").performClick()
        rule.waitForIdle()
        assertEquals(listOf("voice p:anna - ogg via !w"), calls("voice"))
    }

    @Test fun `after a recording is thrown away the next one follows the chat again`() {
        merged(voice = "opus")
        allowMicrophone()
        ui.show(rule, DemoScreen.Voice)
        said("Start recording").performClick()
        org.robolectric.shadows.ShadowSystemClock.advanceBy(java.time.Duration.ofSeconds(4))
        said("Stop recording").performClick()
        chooses("whatsapp", "!w", "opus")
        said("Discard").performClick()
        rule.waitForIdle()
        text("Record for WhatsApp").assertExists()
        chooses("telegram", "!t", "none")
        text("No voice messages here").assertExists()
        said("Start recording").assertIsNotEnabled()
    }

    @Test fun `the network of a recording survives a restart, the quote is not stored`() {
        val saved = SavedStateHandle()
        VoiceViewModel(ui.app, saved).aim(Target("Anna: secret", "whatsapp", "!w", VoiceFormat.Opus))
        assertEquals(Target(null, "whatsapp", "!w", VoiceFormat.Opus), VoiceViewModel(ui.app, saved).aimed)
        assertTrue(saved.keys().none { "secret" in saved.get<Any>(it).toString() })
        ui.app.wipe()
        assertNull(VoiceViewModel(ui.app, saved).aimed)
    }

    @Test fun `where the message's network takes no voice, only text and emoji are offered`() {
        merged(voice = "none")
        ui.show(rule, DemoScreen.ReplyQuote)
        assertEquals(0, rule.onAllNodesWithContentDescription("Record a voice message").fetchSemanticsNodes().size)
        said("Dictate or type").assertIsDisplayed()
        said("Send an emoji").assertIsDisplayed()
    }

    @Test fun `no voice while the message to answer, and so its network, is unknown`() {
        merged(voice = "opus")
        phone.threadState("p:anna").update { it.copy(value = it.value!!.copy(messages = it.value!!.messages.filter { message -> message.id != "a3" })) }
        ui.show(rule, DemoScreen.Chat)
        rule.runOnIdle { ui.navigation.navigate(Routes.reply("p:anna", "a3")) }
        rule.waitForIdle()
        text("An earlier message").assertExists()
        gone("via Messenger")
        assertEquals(0, rule.onAllNodesWithContentDescription("Record a voice message").fetchSemanticsNodes().size)
    }

    @Test fun `a refused recording says why and leads back to text`() {
        phone.refuse("p:anna", "a3")
        ui.show(rule, DemoScreen.Chat)
        gone("Tap to try again")
        text("Not on this network").performClick()
        rule.waitForIdle()
        text("Not sent. This network doesn't take voice messages.").assertExists()
        gone("Try again")
        scrollTo("Reply with text")
        text("Reply with text").performClick()
        rule.waitForIdle()
        assertEquals("reply/{id}?to={to}", ui.navigation.currentDestination?.route)
        assertEquals("a3", ui.navigation.currentBackStackEntry?.arguments?.getString("to"))
        assertEquals(emptyList<String>(), calls("retry"))
    }

    @Test fun `a refused recording never leads to a message that only looks the same`() {
        phone.refuse("p:anna", "a3")
        phone.threadState("p:anna").update { loaded ->
            loaded.copy(value = loaded.value!!.let { thread ->
                // The WhatsApp message is out of the loaded part; the same words over Messenger are in it.
                thread.copy(messages = thread.messages.map { if (it.id == "a3") it.copy(id = "twin", network = "messenger") else it })
            })
        }
        ui.show(rule, DemoScreen.Chat)
        text("Not on this network").performClick()
        rule.waitForIdle()
        scrollTo("Reply with text")
        text("Reply with text").performClick()
        rule.waitForIdle()
        assertEquals("a3", ui.navigation.currentBackStackEntry?.arguments?.getString("to"))
        gone("via Messenger")
    }

    @Test fun `without the exact message a refused recording offers no text`() {
        phone.refuse("p:anna", "a3")
        phone.threadState("p:anna").update { it.copy(value = it.value!!.copy(messages = it.value!!.messages.map { message -> message.copy(replyToId = null) })) }
        ui.show(rule, DemoScreen.Chat)
        text("Not on this network").performClick()
        rule.waitForIdle()
        text("Not sent. This network doesn't take voice messages.").assertExists()
        gone("Reply with text")
    }

    @Test fun `a waiting message is neither sending nor failed, and can be opened`() {
        ui.show(rule, DemoScreen.ChatWaiting)
        text("Waiting for phone").assertIsDisplayed()
        gone("Sending…")
        gone("Not sent")
        text("Order me a tea?").performClick()
        rule.waitForIdle()
        text("Waiting for phone. It sends by itself.").assertExists()
        gone("Try again")
        assertEquals(0, rule.onAllNodesWithContentDescription("More reactions").fetchSemanticsNodes().size)
        rule.runOnIdle { phone.threadState("p:anna").update { it.copy(value = it.value!!.copy(messages = it.value!!.messages.map { message -> if (message.status == "waiting") message.copy(status = "sending") else message })) } }
        rule.waitForIdle()
        text("Sending…").assertExists()
    }

    // --- Repeated ids

    @Test fun `a chat listed twice is one row`() {
        phone.inboxes.getValue(InboxFilter.Main).update { it.copy(value = it.value!!.let { inbox -> inbox.copy(chats = inbox.chats + inbox.chats.first()) }) }
        ui.show(rule)
        assertEquals(1, rule.onAllNodesWithContentDescription("Anna Nowak", substring = true).fetchSemanticsNodes().size)
    }

    @Test fun `a message listed twice is one bubble`() {
        phone.threadState("p:anna").update { it.copy(value = it.value!!.let { thread -> thread.copy(messages = thread.messages + thread.messages.last()) }) }
        ui.show(rule, DemoScreen.Chat)
        assertEquals(1, rule.onAllNodesWithText("See you at six by the main entrance").fetchSemanticsNodes().size)
    }

    @Test fun `a poll that repeats a choice still opens`() {
        phone.threadState("r:trip").update { loaded ->
            loaded.copy(value = loaded.value!!.let { thread ->
                thread.copy(messages = thread.messages.map { message -> message.copy(poll = message.poll?.let { it.copy(options = it.options + it.options.first()) }) })
            })
        }
        ui.show(rule, DemoScreen.MessagePoll)
        scrollTo("Vote")
        text("Vote").assertExists()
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

    @Test fun `a double yes archives once and leaves the chat`() {
        ui.show(rule, DemoScreen.Chat)
        rule.runOnIdle { ui.navigation.navigate(Routes.actions("p:anna")) }
        rule.waitForIdle()
        scrollTo("Archive")
        text("Archive").performClick()
        rule.waitForIdle()
        confirm().doubleTapParent()
        assertEquals(listOf("archive p:anna true"), calls("archive"))
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    /** The options of a chat that has just been read. */
    private fun optionsAfterReading() {
        ui.show(rule, DemoScreen.Chat)
        readable()
        rule.runOnIdle { ui.navigation.navigate(Routes.actions("p:anna")) }
        rule.waitForIdle()
        scrollTo("Mark as unread")
    }

    @Test fun `marking as unread twice asks once and leaves the chat`() {
        optionsAfterReading()
        text("Mark as unread").doubleTap()
        assertEquals(listOf("unread p:anna"), calls("unread"))
        assertEquals(Routes.Chats, ui.navigation.currentDestination?.route)
    }

    @Test fun `a tap that asks nothing changes nothing`() {
        optionsAfterReading()
        rule.runOnIdle { ui.app.act("read:p:anna", "") { Outcome.Ok(Unit) } }
        text("Mark as unread").performClick()
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("unread"))
        assertEquals(false, ui.app.known["p:anna"]?.isUnread)
        assertEquals("actions/{id}", ui.navigation.currentDestination?.route)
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

    @Test fun `a double tap on a reaction gives it once`() {
        ui.show(rule, DemoScreen.Message)
        said("❤️").doubleTap()
        assertEquals(listOf("react a9 ❤️ false"), calls("react"))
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

    private fun allowMicrophone() =
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)

    @Test fun `without the microphone the screen explains itself`() {
        ui.show(rule, DemoScreen.Voice)
        said("Start recording").performClick()
        assertEquals("asks before it records", 0, ui.recorder.starts)
    }

    @Test fun `a recording is sent once, and leaving sends nothing`() {
        allowMicrophone()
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
        allowMicrophone()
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

    // --- Searching

    @Test fun `search offers the recent chats before any word is entered`() {
        ui.show(rule)
        said("Search by name").performClick()
        rule.waitForIdle()
        said("Type a name").assertIsDisplayed()
        said("Say a name").assertIsDisplayed()
        assertTrue(rule.onAllNodesWithContentDescription("Anna Nowak", substring = true).fetchSemanticsNodes().isNotEmpty())
        assertEquals(emptyList<String>(), calls("search"))
    }

    @Test fun `a typed name is searched on the same screen`() {
        ui.keyboard = FakeKeyboard("mama")
        ui.show(rule, DemoScreen.SearchStart)
        said("Type a name").performClick()
        rule.waitForIdle()
        assertEquals(listOf("search mama"), calls("search"))
        assertEquals("search?q={q}", ui.navigation.currentDestination?.route)
        assertTrue(rule.onAllNodesWithContentDescription("Mama", substring = true).fetchSemanticsNodes().isNotEmpty())
        assertEquals(0, rule.onAllNodesWithContentDescription("Anna Nowak", substring = true).fetchSemanticsNodes().size)
    }

    @Test fun `a dictated name needs no keyboard and loses its full stop`() {
        val keyboard = FakeKeyboard("Mama.").also { ui.keyboard = it }
        ui.show(rule, DemoScreen.SearchStart)
        said("Say a name").performClick()
        rule.waitForIdle()
        assertEquals(listOf<String?>(android.speech.RecognizerIntent.ACTION_RECOGNIZE_SPEECH), keyboard.asked)
        assertEquals(listOf("search Mama"), calls("search"))
    }

    @Test fun `leaving the keyboard empty keeps the recent chats`() {
        ui.keyboard = FakeKeyboard(null)
        ui.show(rule, DemoScreen.SearchStart)
        said("Type a name").performClick()
        rule.waitForIdle()
        assertEquals(emptyList<String>(), calls("search"))
        assertTrue(rule.onAllNodesWithContentDescription("Anna Nowak", substring = true).fetchSemanticsNodes().isNotEmpty())
    }

    @Test fun `without the phone search looks through the chats on the watch`() {
        ui.show(rule, DemoScreen.SearchOffline)
        text("Phone not connected").assertIsDisplayed()
        assertTrue(rule.onAllNodesWithContentDescription("Anna Nowak", substring = true).fetchSemanticsNodes().isNotEmpty())
        phone.failWith = null
        scrollTo("Try again")
        text("Try again").performClick()
        rule.waitForIdle()
        gone("Phone not connected")
        assertEquals(2, calls("search an").size)
    }

    // --- Volume

    private fun play() {
        said("Play voice message").performClick()
        rule.waitUntil(10_000) { ui.app.player.state.value.phase == PlayPhase.Playing }
        rule.waitForIdle()
    }

    @OptIn(androidx.compose.ui.test.ExperimentalTestApi::class)
    private fun turnBezel(pixels: Float) {
        rule.onNodeWithTag("conversation").performRotaryScrollInput { rotateToScrollVertically(pixels) }
        rule.waitForIdle()
    }

    @Test fun `the volume can be tapped while a voice note plays and Reply is back afterwards`() {
        ui.show(rule, DemoScreen.MessageVoice)
        assertEquals(0, rule.onAllNodesWithContentDescription("Louder").fetchSemanticsNodes().size)
        play()
        said("Louder").performClick()
        said("Louder").performClick()
        said("Quieter").performClick()
        assertEquals(9, ui.player.level)
        said("Pause").performClick()
        rule.waitForIdle()
        assertEquals(0, rule.onAllNodesWithContentDescription("Louder").fetchSemanticsNodes().size)
    }

    @Test fun `the bezel sets the volume only while a voice note plays`() {
        ui.show(rule, DemoScreen.ChatPlaying)
        rule.waitUntil(10_000) { ui.app.player.state.value.phase == PlayPhase.Playing }
        rule.waitForIdle()
        gone("Reply")
        turnBezel(136f)
        assertEquals(9, ui.player.level)
        turnBezel(-136f)
        turnBezel(-136f)
        assertEquals(7, ui.player.level)
        rule.runOnIdle { ui.app.player.stop() }
        rule.waitForIdle()
        text("Reply").assertExists()
        turnBezel(-136f)
        assertEquals(7, ui.player.level)
    }

    // --- Speed and haptics

    @Test fun `a tap changes the speed and the time that is left`() {
        ui.show(rule, DemoScreen.MessageVoice)
        play()
        said("Speed 1.25×").performClick()
        assertEquals(1.5f, ui.player.speed)
        assertEquals(1.5f, ui.player.chosenSpeed)
        said("Speed 1.5×").assertIsDisplayed()
        assertEquals(listOf(HapticFeedbackType.TextHandleMove), ui.haptics.felt)
    }

    @Test fun `every step of the volume ticks and the end of the scale is silent`() {
        ui.show(rule, DemoScreen.ChatPlaying)
        rule.waitUntil(10_000) { ui.app.player.state.value.phase == PlayPhase.Playing }
        rule.waitForIdle()
        ui.player.level = 14
        rule.runOnIdle { ui.app.player.turnVolume(louder = false) }
        turnBezel(136f)
        turnBezel(136f)
        assertEquals(2, ui.haptics.felt.size)
        turnBezel(136f)
        assertEquals(2, ui.haptics.felt.size)
    }

    @Test fun `a swipe back ticks once and a screen that closes by itself does not`() {
        ui.show(rule, DemoScreen.Reply)
        rule.onRoot().performTouchInput { swipeRight(startX = 5f, endX = 380f, durationMillis = 200) }
        rule.waitForIdle()
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        assertEquals(listOf(HapticFeedbackType.GestureEnd), ui.haptics.felt)
        // What the library does for a swipe since Wear OS 6.
        rule.runOnIdle { ui.navigation.popBackStack() }
        rule.waitForIdle()
        assertEquals(2, ui.haptics.felt.size)
    }

    @Test fun `a sent reply is confirmed without a second buzz for its screen`() {
        ui.show(rule, DemoScreen.Reply)
        scrollTo("Send: On my way")
        said("Send: On my way").performClick()
        rule.waitForIdle()
        assertEquals("chat/{id}", ui.navigation.currentDestination?.route)
        assertEquals(listOf(HapticFeedbackType.Confirm), ui.haptics.felt)
    }
}
