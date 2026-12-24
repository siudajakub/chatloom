// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ContractTest {
    @Test
    fun readsTheSharedFixtures() {
        val inbox = WireJson.decodeFromString(Inbox.serializer(), fixture("inbox.json"))
        assertEquals(listOf("p:anna", "r:team", "r:old"), inbox.chats.map { it.id })
        assertTrue(inbox.chats[1].isUnread)
        assertTrue(inbox.chats[2].ephemeral)
        assertTrue(WireJson.decodeFromString(Inbox.serializer(), fixture("inbox-hidden.json")).hidden)

        val response = WireJson.decodeFromString(Response.serializer(), fixture("messages.json"))
        val thread = WireJson.decodeFromJsonElement(Thread.serializer(), response.result!!)
        assertEquals("c1", thread.cursor)
        assertEquals("done", thread.messages[2].transcript!!.state)
        assertEquals("hologram", thread.messages.last().kind)

        val error = WireJson.decodeFromString(Response.serializer(), fixture("error.json"))
        assertFalse(error.ok)
        assertEquals(Failure.NeedsReview, Failure.of(error.error))
    }

    @Test
    fun toleratesNewFieldsNullsAndUnknownCodes() {
        val chat = WireJson.decodeFromString(Chat.serializer(), """{"id":"x","title":null,"unread":null,"voice":"flac","new":{"a":[1]}}""")
        assertEquals("", chat.title)
        assertEquals("flac", chat.voice)
        assertEquals(Failure.Internal, Failure.of("brand_new"))
        assertEquals(Failure.SignedOut, Failure.of("signed_out"))
    }

    @Test
    fun suggestionsNeedAPhoneThatSaysSoAndAChatThatDoesNotForbidThem() {
        fun hello(json: String) = WireJson.decodeFromString(Hello.serializer(), json).suggestions
        assertFalse(hello("{}"))
        assertFalse(hello("""{"suggestions":null}"""))
        assertTrue(hello("""{"suggestions":true}"""))
        fun chat(extra: String) = WireJson.decodeFromString(Chat.serializer(), """{"id":"x"$extra}""").suggest
        assertTrue(chat(""))
        assertFalse(chat(""","suggest":false"""))
    }

    @Test
    fun aRecordingFollowsTheMessageItAnswers() {
        val chat = WireJson.decodeFromString(Chat.serializer(), """{"id":"x","voice":"aac","route":"w1"}""")
        assertEquals("w1", chat.route)
        fun message(voice: String) = WireJson.decodeFromString(Message.serializer(), """{"id":"m"$voice}""")
        assertEquals("aac", chat.voiceFor(null))
        assertEquals("aac", chat.voiceFor(message("")))
        assertEquals("opus", chat.voiceFor(message(""","voice":"opus"""")))
        assertEquals("none", chat.voiceFor(message(""","voice":"none"""")))
        assertEquals("aac", chat.voiceFor(message(""","voice":"flac"""")))
    }

    @Test
    fun choosesTheNearbyPhone() {
        val far = PhoneNode("a", false)
        val near = PhoneNode("b", true)
        assertEquals(Phone.Found("b"), choosePhone(listOf(far, near), true, emptyList()))
        assertEquals(Phone.Found("a"), choosePhone(listOf(far), true, emptyList()))
        assertEquals(Phone.NoApp, choosePhone(emptyList(), known = false, connected = listOf(near)))
        assertEquals(Phone.Unreachable, choosePhone(emptyList(), known = true, connected = listOf(near)))
        assertEquals(Phone.Unreachable, choosePhone(emptyList(), known = false, connected = emptyList()))
    }
}
