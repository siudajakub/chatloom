// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import java.nio.file.Files
import java.util.Base64
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DataLayerRepositoryTest {
    private val root = Files.createTempDirectory("watch").toFile()
    private val start = 1_798_045_200_000L

    @After
    fun clean() {
        root.deleteRecursively()
    }

    /** One process: closing it and making another one is a restart with the same files. */
    private inner class App(private val test: TestScope) {
        private val job = Job(test.backgroundScope.coroutineContext[Job])
        private val scope = kotlinx.coroutines.CoroutineScope(test.backgroundScope.coroutineContext + job)
        val phone = FakePhone(scope)
        val store = WatchStore(root)
        var redraws = 0
        val repo = DataLayerRepository(
            phone, store, scope, StandardTestDispatcher(test.testScheduler),
            now = { start + test.testScheduler.currentTime }, onSnapshot = { redraws++ },
        )

        init {
            phone.receive = { node, body -> repo.onMessage(node, Paths.RESPONSE, body) }
            phone.answers["hello"] = { """{"protocol":1,"accent":"#112233"}""" }
            phone.answers["subscribe"] = { "{}" }
        }

        fun <T> watch(flow: Flow<T>): Pair<MutableList<T>, Job> {
            val seen = mutableListOf<T>()
            return seen to scope.launch { flow.collect { seen += it } }
        }

        suspend fun event(json: String) = repo.onMessage("phone", Paths.EVENT, Frame.wrap(json)!!)
        fun kill() = scope.cancel()
    }

    private fun inbox(vararg chats: String, hasMore: Boolean = false, unread: Int = 0, at: Long = start) =
        """{"unread":$unread,"updatedAt":$at,"hasMore":$hasMore,"chats":[${chats.joinToString(",")}]}"""

    private fun chat(id: String, extra: String = "") = """{"id":"$id","title":"T$id","preview":"secret $id","ts":$start$extra}"""
    private fun message(id: String, text: String, own: Boolean = false, ts: Long = start, extra: String = "") =
        """{"id":"$id","own":$own,"kind":"text","text":"$text","ts":$ts$extra}"""

    private fun thread(vararg messages: String, chat: String = chat("c"), cursor: String? = null) =
        """{"chat":$chat,"messages":[${messages.joinToString(",")}],"hasMore":${cursor != null}""" +
            (cursor?.let { ""","cursor":"$it"}""" } ?: "}")

    private fun disk() = root.walk().filter { it.isFile }.joinToString("\n") { it.readText() }

    private fun Loaded<Thread>.shown() = value?.messages.orEmpty().map { it.id to it.status }

    // Reading

    @Test
    fun cachedFirstThenFresh() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("a")) }
        first.watch(first.repo.inbox(InboxFilter.Main))
        runCurrent()
        first.kill()

        val second = App(this)
        second.phone.answers["inbox"] = FakePhone.after(5_000, inbox(chat("a"), chat("b")))
        val (seen, _) = second.watch(second.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertEquals(listOf("a") to true, seen.last().value!!.chats.map { it.id } to seen.last().stale)
        advanceTimeBy(5_001)
        assertEquals(listOf("a", "b") to false, seen.last().value!!.chats.map { it.id } to seen.last().stale)
        assertEquals(Link.Connected, second.repo.link.value)
        assertEquals("#112233", second.repo.hello.value.accent)
    }

    @Test
    fun noPhoneIsReportedAtOnceAndTheCacheStays() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a")) }
        val (seen, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        app.phone.phone = Phone.Unreachable
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        assertEquals(Failure.PhoneUnreachable, seen.last().error)
        assertEquals("a", seen.last().value!!.chats.single().id)
        app.phone.phone = Phone.NoApp
        assertEquals(Outcome.Failed(Failure.NoPhoneApp), app.repo.pin("a", true))
        assertEquals(Link.NoPhoneApp, app.repo.link.value)
    }

    @Test
    fun aSilentPhoneTimesOutAfterThirtySeconds() = runTest {
        val app = App(this)
        val result = async { app.repo.pin("a", true) }
        advanceTimeBy(29_000)
        assertFalse(result.isCompleted)
        advanceTimeBy(1_100)
        assertEquals(Outcome.Failed(Failure.Timeout), result.await())
    }

    @Test
    fun aStartingPhoneIsAskedAgainForReadsOnly() = runTest {
        val app = App(this)
        var calls = 0
        app.phone.answers["inbox"] = { if (calls++ == 0) "!not_ready" else inbox(chat("a")) }
        app.repo.refreshInbox(InboxFilter.Main)
        assertEquals(2, calls)
        app.phone.answers["pin"] = { "!not_ready" }
        assertEquals(Outcome.Failed(Failure.NotReady), app.repo.pin("a", true))
        assertEquals(1, app.phone.sent("pin").size)
    }

    @Test
    fun morePagesSurviveARefreshAndAreDeduplicated() = runTest {
        val app = App(this)
        val all = (0 until 70).map { "c$it" }.toMutableList()
        app.phone.answers["inbox"] = { request ->
            val offset = request.text("offset")!!.toInt()
            inbox(*all.drop(offset).take(30).map { chat(it) }.toTypedArray(), hasMore = offset + 30 < all.size)
        }
        val (seen, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        all.add(0, "new")
        val both = listOf(async { app.repo.loadMoreInbox(InboxFilter.Main) }, async { app.repo.loadMoreInbox(InboxFilter.Main) })
        both.awaitAll()
        runCurrent()
        // The order moved by one: the row that was sent twice is shown once.
        assertEquals((0 until 59).map { "c$it" }, seen.last().value!!.chats.map { it.id })
        assertEquals(2, app.phone.sent("inbox").size)

        app.event("""{"v":1,"type":"inbox"}""")
        advanceTimeBy(10)
        assertEquals(listOf("new") + (0 until 59).map { "c$it" }, seen.last().value!!.chats.map { it.id })
        app.repo.loadMoreInbox(InboxFilter.Main)
        runCurrent()
        assertEquals(71, seen.last().value!!.chats.size)
        assertFalse(seen.last().value!!.hasMore)
        assertEquals(30, app.store.inbox(InboxFilter.Main)!!.chats.size)
    }

    @Test
    fun olderMessagesStayAcrossRefreshes() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { request ->
            if (request.text("before") == "k1") thread(message("1", "a"), message("2", "b"))
            else thread(message("2", "b"), message("3", "c"), cursor = "k1")
        }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        assertEquals(Outcome.Ok(Unit), app.repo.loadOlder("c"))
        runCurrent()
        assertEquals(listOf("1", "2", "3"), seen.last().value!!.messages.map { it.id })
        assertFalse(seen.last().value!!.hasMore)

        app.phone.answers["messages"] = { thread(message("3", "c!"), message("4", "d"), cursor = "k2") }
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        runCurrent()
        assertEquals(listOf("1", "2", "3", "4"), seen.last().value!!.messages.map { it.id })
        assertEquals("c!", seen.last().value!!.messages[2].text)

        // Nothing in common: a gap must not look like a whole conversation.
        app.phone.answers["messages"] = { thread(message("9", "z"), cursor = "k9") }
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        runCurrent()
        assertEquals(listOf("9"), seen.last().value!!.messages.map { it.id })
        assertTrue(seen.last().value!!.hasMore)
    }

    // Live updates

    @Test
    fun subscribesOnlyWhileSomethingIsShown() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "a")) }
        val (_, viewer) = app.watch(app.repo.thread("c"))
        runCurrent()
        assertEquals(1, app.phone.sent("subscribe").size)
        assertEquals("c", app.phone.sent("subscribe").single().text("chatId"))
        advanceTimeBy(80_000)
        assertEquals(2, app.phone.sent("subscribe").size)
        viewer.cancel()
        advanceTimeBy(300_000)
        assertEquals(2, app.phone.sent("subscribe").size)
        val before = app.phone.requests.size
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        runCurrent()
        assertEquals(before, app.phone.requests.size)
    }

    @Test
    fun renewalIsNeverLaterThanNinetySecondsAfterLeavingAChat() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.phone.answers["messages"] = { thread(message("1", "a")) }
        val times = mutableListOf<Long>()
        app.phone.answers["subscribe"] = { times += testScheduler.currentTime; "{}" }
        app.watch(app.repo.inbox(InboxFilter.Main))
        val (_, chat) = app.watch(app.repo.thread("c"))
        advanceTimeBy(60_000)
        chat.cancel()
        advanceTimeBy(200_000)
        assertTrue(times.toString(), times.zipWithNext { a, b -> b - a }.all { it < 90_000 })
    }

    @Test
    fun aReturningPhoneRefreshesWhatIsShown() = runTest {
        val app = App(this)
        app.phone.phone = Phone.Unreachable
        app.phone.answers["messages"] = { thread(message("1", "a")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        assertEquals(Failure.PhoneUnreachable, seen.last().error)
        app.phone.phone = Phone.Found("phone")
        app.repo.onPhoneChanged()
        runCurrent()
        assertEquals(listOf("1"), seen.last().value!!.messages.map { it.id })
        assertNull(seen.last().error)
    }

    // Privacy

    @Test
    fun disappearingChatsNeverReachTheDisk() = runTest {
        val app = App(this)
        val private = chat("e", ""","ephemeral":true,"avatar":"ref-avatar"""")
        app.phone.answers["inbox"] = { inbox(private, chat("a")) }
        app.phone.answers["messages"] = {
            thread(message("1", "hush", extra = ""","media":{"ref":"ref-photo"}"""), chat = private)
        }
        app.phone.answers["image"] = { """{"data":"${Base64.getEncoder().encodeToString("pixels".toByteArray())}"}""" }
        app.phone.answers["sendText"] = { null }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        val (seen, _) = app.watch(app.repo.thread("e"))
        runCurrent()
        app.repo.sendText("e", "my own secret")
        app.repo.image("ref-photo", 100)
        app.repo.image("ref-avatar", 100)
        runCurrent()
        assertEquals("secret e", list.last().value!!.chats.first().preview)
        assertEquals(2, seen.last().value!!.messages.size)
        val stored = disk()
        listOf("secret e", "Te", "hush", "my own secret", "pixels").forEach { assertFalse(it, it in stored) }
        assertTrue("secret a" in stored)
    }

    @Test
    fun hiddenEmptiesMemoryAndDiskAndNoLateAnswerRefillsThem() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c"), unread = 4) }
        app.phone.answers["messages"] = { thread(message("1", "hush")) }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        assertTrue("hush" in disk())

        app.phone.answers["messages"] = FakePhone.after(5_000, thread(message("1", "hush"), message("2", "late")))
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"unread":4,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertTrue(list.last().value!!.hidden)
        assertEquals(4, list.last().value!!.unread)
        assertEquals(Failure.ContentHidden, seen.last().error)
        assertNull(seen.last().value)
        assertTrue(app.repo.hello.value.hidden)
        app.phone.answers["inbox"] = { """{"hidden":true,"unread":4}""" }
        advanceTimeBy(6_000)
        assertNull(seen.last().value)
        assertFalse("hush" in disk())
        assertFalse("late" in disk())
        assertTrue(app.store.inbox(InboxFilter.Main)!!.hidden)
    }

    @Test
    fun removingTheWatchLockEmptiesTheCacheWithoutThePhone() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("a")) }
        first.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        first.kill()
        val second = App(this)
        second.phone.secure = false
        second.phone.phone = Phone.Unreachable
        val (seen, _) = second.watch(second.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertNull(seen.last().value)
        assertFalse("secret" in disk())
    }

    @Test
    fun aPublishedCopyFromBeforeIsNotTrustedWithoutALock() = runTest {
        val app = App(this)
        app.phone.secure = false
        app.phone.answers["inbox"] = { """{"hidden":true,"unread":1}""" }
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a")))!!)
        runCurrent()
        assertFalse("secret" in disk())
        assertTrue(app.store.inbox(InboxFilter.Main)!!.hidden)
    }

    @Test
    fun aDamagedCacheIsDropped() = runTest {
        File(root, "content").mkdirs()
        File(root, "content/inbox-main.json").writeText("{\"chats\":[{")
        File(root, "outbox.json").writeText("nonsense")
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a")) }
        val (seen, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertEquals("a", seen.last().value!!.chats.single().id)
    }

    // Published inbox

    @Test
    fun thePublishedInboxFeedsTheSurfacesOnlyWhenTheyChange() = runTest {
        val app = App(this)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 1))!!)
        assertEquals(1, app.redraws)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 2))!!)
        assertEquals(1, app.redraws)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), unread = 9, at = start))!!)
        assertEquals(1, app.store.inbox(InboxFilter.Main)!!.unread)
        assertTrue(app.phone.requests.isEmpty())
    }

    // Sending

    @Test
    fun aSentMessageIsReplacedInOneStep() = runTest {
        val app = App(this)
        var real = thread(message("1", "hi"))
        app.phone.answers["messages"] = { real }
        app.phone.answers["sendText"] = { real = thread(message("1", "hi"), message("2", "hey", own = true)); """{"state":"sent"}""" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        seen.clear()
        app.repo.sendText("c", "hey", replyTo = "1")
        advanceTimeBy(100)
        val request = app.phone.sent("sendText").single()
        assertEquals("1", request.text("replyTo"))
        // Never none and never two of it.
        assertTrue(seen.map { it.shown() }.toString(), seen.all { it.value!!.messages.count { m -> m.text == "hey" } <= 1 })
        val from = seen.indexOfFirst { it.value!!.messages.size == 2 }
        assertTrue(seen.drop(from).all { it.value!!.messages.size == 2 })
        assertEquals("2", seen.last().value!!.messages.last().id)
        assertEquals(emptyList<PendingSend>(), app.store.outbox())
    }

    @Test
    fun withoutAPhoneItFailsAndRetryUsesTheSameAction() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.phone = Phone.Unreachable
        app.repo.sendText("c", "hey")
        runCurrent()
        val pending = seen.last().value!!.messages.last()
        assertEquals("failed", pending.status)
        assertTrue(app.phone.sent("sendText").isEmpty())

        app.phone.phone = Phone.Found("phone")
        app.phone.answers["sendText"] = { """{"state":"failed"}""" }
        app.repo.retry("c", pending.id)
        app.repo.retry("c", pending.id)
        runCurrent()
        assertEquals("failed", seen.last().value!!.messages.last().status)
        app.phone.answers["sendText"] = { """{"state":"sent"}""" }
        app.repo.retry("c", pending.id)
        runCurrent()
        assertEquals("sent", seen.last().value!!.messages.last().status)
        app.repo.retry("c", pending.id)
        runCurrent()
        val actions = app.phone.sent("sendText").map { it.text("actionId") }
        assertEquals(2, actions.size)
        assertEquals(setOf(pending.id.removePrefix("local:")), actions.toSet())
    }

    @Test
    fun anUncertainSendIsNeverRepeatedByItselfAndALateAnswerSettlesIt() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        app.repo.sendText("c", "hey")
        advanceTimeBy(31_000)
        assertEquals("unconfirmed", seen.last().value!!.messages.last().status)
        advanceTimeBy(300_000)
        val request = app.phone.sent("sendText").single()

        // Not reaching the phone now does not prove that the first attempt failed.
        app.phone.phone = Phone.Unreachable
        app.repo.retry("c", seen.last().value!!.messages.last().id)
        runCurrent()
        assertEquals("unconfirmed", seen.last().value!!.messages.last().status)

        app.phone.respond(request.id, """{"state":"sent"}""")
        runCurrent()
        assertEquals("sent", seen.last().value!!.messages.last().status)
    }

    @Test
    fun aRestartKeepsTheSendAndItsAnswerStillCounts() = runTest {
        val first = App(this)
        first.phone.answers["messages"] = { thread(message("1", "hi")) }
        first.watch(first.repo.thread("c"))
        runCurrent()
        first.repo.sendText("c", "hey")
        runCurrent()
        val request = first.phone.sent("sendText").single()
        first.kill()

        val second = App(this)
        second.phone.phone = Phone.Unreachable
        val (seen, _) = second.watch(second.repo.thread("c"))
        runCurrent()
        assertEquals("unconfirmed", seen.last().value!!.messages.last().status)
        assertTrue(second.phone.requests.isEmpty())
        second.phone.respond(request.id, """{"state":"sent"}""")
        runCurrent()
        assertEquals("sent", seen.last().value!!.messages.last().status)
    }

    @Test
    fun messagesLeaveInTheOrderTheyWereWritten() = runTest {
        val app = App(this)
        app.phone.answers["sendText"] = { request ->
            if (request.text("text") == "one") kotlinx.coroutines.delay(4_000)
            """{"state":"sent"}"""
        }
        app.repo.sendText("c", "one")
        app.repo.sendText("c", "two")
        app.repo.sendText("d", "other chat")
        advanceTimeBy(1_000)
        assertEquals(listOf("one", "other chat"), app.phone.sent("sendText").map { it.text("text") })
        advanceTimeBy(4_000)
        assertEquals("two", app.phone.sent("sendText").last().text("text"))
    }

    @Test
    fun aVoiceMessageGoesBeforeItsRequestAndIsDeletedOnceSent() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.repo.refreshInbox(InboxFilter.Main)
        val recording = File(root, "rec.ogg").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        app.phone.takesFiles = false
        app.repo.sendVoice("c", Recording(recording, 3_000, List(250) { it * 10 }))
        runCurrent()
        assertFalse(recording.exists())
        assertTrue(app.phone.sent("sendVoice").isEmpty())
        val pending = app.store.outbox().single()
        assertEquals(PendingSend.FAILED, pending.state)
        assertTrue(pending.waveform.size <= 100 && pending.waveform.max() <= 1024)
        assertEquals(Outcome.Ok(File(pending.file!!)), app.repo.voiceFile("c", pending.localId))

        app.phone.takesFiles = true
        app.phone.answers["sendVoice"] = { request ->
            assertArrayEquals(byteArrayOf(1, 2, 3), app.phone.files["/chatloom/v1/voice/" + request.text("actionId")])
            """{"state":"queued"}"""
        }
        app.repo.retry("c", pending.localId)
        runCurrent()
        assertEquals(PendingSend.QUEUED, app.store.outbox().single().state)
        assertTrue(File(pending.file).exists())
        app.phone.respond("send-" + pending.actionId, """{"state":"sent"}""")
        runCurrent()
        assertFalse(File(pending.file).exists())
    }

    @Test
    fun aTrustQuestionIsReported() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["sendText"] = { "!needs_review" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.repo.sendText("c", "hey")
        runCurrent()
        assertEquals(Failure.NeedsReview, seen.last().error)
        assertEquals("failed", seen.last().value!!.messages.last().status)
    }

    // Images, files, links

    @Test
    fun atMostTwoImagesAtOnceAndEachOnlyOnce() = runTest {
        val app = App(this)
        val data = Base64.getEncoder().encodeToString(ByteArray(1_000) { 5 })
        app.phone.answers["image"] = FakePhone.after(1_000, """{"data":"$data"}""")
        val all = (0 until 6).map { async { app.repo.image("r$it", 999) } }
        advanceTimeBy(3_100)
        assertTrue(all.awaitAll().all { it!!.size == 1_000 })
        assertEquals(2, app.phone.mostActive)
        app.repo.image("r0", 480)
        assertEquals(6, app.phone.sent("image").size)
        app.kill()
        val restarted = App(this)
        assertEquals(1_000, restarted.repo.image("r0", 480)!!.size)
        assertTrue(restarted.phone.requests.isEmpty())
    }

    @Test
    fun aMissingImageIsNotAskedForAgainRightAway() = runTest {
        val app = App(this)
        app.phone.answers["image"] = { "!not_found" }
        assertNull(app.repo.image("x", 100))
        assertNull(app.repo.image("x", 100))
        assertEquals(1, app.phone.sent("image").size)
    }

    @Test
    fun aVoiceFileMayArriveBeforeOrAfterItsAnswer() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "v"), message("2", "v")) }
        app.watch(app.repo.thread("c"))
        runCurrent()
        for ((message, fileFirst) in listOf("1" to true, "2" to false)) {
            val asked = CompletableDeferred<String>()
            app.phone.answers["media"] = { request ->
                asked.complete(request.id)
                if (fileFirst) kotlinx.coroutines.delay(500)
                """{"mime":"audio/ogg"}"""
            }
            val result = async { app.repo.voiceFile("c", message) }
            val id = asked.await()
            if (!fileFirst) advanceTimeBy(700)
            app.repo.mediaTarget(id)!!.apply { parentFile!!.mkdirs(); writeText("sound") }
            app.repo.onMediaReceived(id, true)
            assertEquals("sound", (result.await() as Outcome.Ok).value.readText())
        }
        assertNull(app.repo.mediaTarget("unknown-request"))
    }

    @Test
    fun opensTheLinkOfTheChatOrTheApp() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a", ""","link":"pl.personal.chat://chat/x"""")) }
        app.repo.refreshInbox(InboxFilter.Main)
        app.repo.openOnPhone("a")
        app.repo.openOnPhone(null)
        assertEquals(listOf("pl.personal.chat://chat/x", "pl.personal.chat://chat"), app.phone.links)
    }

    @Test
    fun explicitMarkAsReadIsNeverConfusedWithShown() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["markRead"] = { "{}" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.answers["sendText"] = { null }
        app.repo.sendText("c", "x")
        runCurrent()
        app.repo.markRead("c", seen.last().value!!.messages.last().id)
        app.repo.markRead("c", null)
        assertEquals(listOf("1", null), app.phone.sent("markRead").map { it.text("messageId") })
    }
}
