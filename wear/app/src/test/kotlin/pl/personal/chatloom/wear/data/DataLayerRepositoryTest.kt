// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataOutputStream
import java.io.File
import java.nio.file.Files
import java.util.Base64
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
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
        var tiles = 0
        var complications = 0
        val waiting = mutableListOf<Boolean>()
        val repo = DataLayerRepository(
            phone, store, scope, StandardTestDispatcher(test.testScheduler),
            now = { start + test.testScheduler.currentTime },
            onSnapshot = { tile, complication ->
                redraws++
                if (tile) tiles++
                if (complication) complications++
            },
            onWaiting = { waiting += it },
        )

        init {
            phone.receive = { node, body -> repo.onMessage(node, Paths.RESPONSE, body) }
            phone.answers["hello"] = { """{"protocol":1,"account":"acc","accent":"#112233"}""" }
            phone.answers["subscribe"] = { "{}" }
        }

        fun <T> watch(flow: Flow<T>): Pair<MutableList<T>, Job> {
            val seen = mutableListOf<T>()
            return seen to scope.launch { flow.collect { seen += it } }
        }

        suspend fun event(json: String) = repo.onMessage("phone", Paths.EVENT, Frame.wrap(json)!!)
        fun kill() = scope.cancel()
    }

    private fun inbox(
        vararg chats: String,
        hasMore: Boolean = false,
        unread: Int = 0,
        at: Long = start,
        account: String? = "acc",
        glance: Boolean = true,
    ) = """{"account":${account?.let { "\"$it\"" }},"glance":$glance,"unread":$unread,"updatedAt":$at,"hasMore":$hasMore,"chats":[${chats.joinToString(",")}]}"""

    private fun chat(id: String, extra: String = "") = """{"id":"$id","title":"T$id","preview":"secret $id","ts":$start$extra}"""
    private fun message(id: String, text: String, own: Boolean = false, ts: Long = start, extra: String = "") =
        """{"id":"$id","own":$own,"kind":"text","text":"$text","ts":$ts$extra}"""

    private fun thread(vararg messages: String, chat: String = chat("c"), cursor: String? = null) =
        """{"chat":$chat,"messages":[${messages.joinToString(",")}],"hasMore":${cursor != null}""" +
            (cursor?.let { ""","cursor":"$it"}""" } ?: "}")

    private fun disk() = root.walk().filter { it.isFile }.joinToString("\n") { it.readText() }

    private fun wire(text: String): ByteArray = ByteArrayOutputStream().also { bytes ->
        DataOutputStream(bytes).run { writeLong(text.length.toLong()); writeBytes(text) }
    }.toByteArray()

    /** What the listener service does with an opened channel. */
    private fun App.receive(requestId: String, body: ByteArray): Outcome<VoiceAudio> =
        repo.mediaReader(requestId)!!(ByteArrayInputStream(body)).also { repo.onMediaReceived(requestId, it) }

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
    fun aSilentPhoneIsGivenTheTimeOfAColdStart() = runTest {
        val app = App(this)
        val result = async { app.repo.pin("a", true) }
        advanceTimeBy(51_000)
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
    fun goingBackToTheListSubscribesToTheListAtOnce() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.phone.answers["messages"] = { thread(message("1", "a")) }
        val (_, list) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        list.cancel()
        val (_, chat) = app.watch(app.repo.thread("c"))
        advanceTimeBy(20_000)
        assertEquals("c", app.phone.sent("subscribe").last().text("chatId"))
        app.watch(app.repo.inbox(InboxFilter.Main))
        chat.cancel()
        advanceTimeBy(5_000)
        assertNull(app.phone.sent("subscribe").last().text("chatId"))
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
        app.phone.changes.emit(Unit)
        runCurrent()
        assertEquals(listOf("1"), seen.last().value!!.messages.map { it.id })
        assertNull(seen.last().error)
    }

    @Test
    fun withoutAScreenNothingRuns() = runTest {
        val app = App(this)
        runCurrent()
        assertEquals(0, app.phone.changes.subscriptionCount.value)
        app.phone.phone = Phone.Unreachable
        val (_, viewer) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertEquals(1, app.phone.changes.subscriptionCount.value)
        viewer.cancel()
        advanceTimeBy(LiveUpdates.LINGER_MS + 1)
        assertEquals(0, app.phone.changes.subscriptionCount.value)
        app.phone.phone = Phone.Found("phone")
        advanceTimeBy(600_000)
        assertTrue(app.phone.requests.map { it.method }.toString(), app.phone.requests.isEmpty())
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
        runCurrent()
        app.phone.answers["inbox"] = { """{"hidden":true,"unread":4}""" }
        app.phone.answers["messages"] = { "!content_hidden" }
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"unread":4,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertTrue(list.last().value!!.hidden)
        assertEquals(4, list.last().value!!.unread)
        assertEquals(Failure.ContentHidden, seen.last().error)
        assertNull(seen.last().value)
        assertTrue(app.repo.hello.value.hidden)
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
    fun aLockRemovedWhileTheAppWasNotRunningIsNotOverruledByAPublishedList() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("a")) }
        first.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        assertTrue(first.store.contentAllowed)
        first.kill()

        // The phone published this while it still believed in the lock, and does not answer now.
        val second = App(this)
        second.phone.secure = false
        second.phone.answers.clear()
        second.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), at = start + 1))!!)
        runCurrent()
        assertFalse("secret" in disk())
        assertNull(second.store.inbox(InboxFilter.Main))
        assertEquals(listOf(false), second.phone.sent("hello").map { it.secure })
    }

    @Test
    fun aLockRemovedDuringARequestKeepsItsAnswerAway() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "v")) }
        app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.answers["image"] = FakePhone.after(1_000, """{"data":"${Base64.getEncoder().encodeToString("pixels".toByteArray())}"}""")
        app.phone.answers["media"] = { """{"mime":"audio/ogg"}""" }
        val image = async { app.repo.image("ref", 100) }
        val sound = async { app.repo.voiceAudio("c", "1") }
        runCurrent()
        val read = app.repo.mediaReader(app.phone.sent("media").single().id)!!
        app.phone.secure = false
        val received = read(ByteArrayInputStream(wire("sound")))
        assertEquals(Outcome.Failed(Failure.ContentHidden), received)
        app.repo.onMediaReceived(app.phone.sent("media").single().id, received)
        advanceTimeBy(2_000)
        assertNull(image.await())
        assertEquals(Outcome.Failed(Failure.ContentHidden), sound.await())
        listOf("pixels", "sound").forEach { assertFalse(it, it in disk()) }
    }

    @Test
    fun aWatchClockThatIsAheadDoesNotBlockTheNextList() = runTest {
        val app = App(this)
        val phoneTime = start - 60 * 60_000
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = phoneTime))!!)
        app.repo.onPublishedInbox(Frame.wrap("""{"account":"acc","hidden":true,"unread":1,"updatedAt":${phoneTime + 1}}""")!!)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), at = phoneTime + 2))!!)
        assertEquals("b", app.store.inbox(InboxFilter.Main)!!.chats.single().id)
        // An older one is still ignored.
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = phoneTime + 1))!!)
        assertEquals("b", app.store.inbox(InboxFilter.Main)!!.chats.single().id)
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

    @Test
    fun aHiddenWatchFaceDoesNotHideTheScreens() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a")) }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"unread":1,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertEquals("a", list.last().value!!.chats.single().id)
    }

    @Test
    fun aChangedWatchLockIsReportedAtOnceAndOnlyOnce() = runTest {
        val first = App(this)
        first.phone.secure = false
        first.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"unread":1,"updatedAt":$start}""")!!)
        runCurrent()
        assertEquals(listOf(false), first.phone.sent("hello").map { it.secure })
        first.kill()

        val second = App(this)
        val published = Frame.wrap("""{"hidden":true,"unread":2,"updatedAt":${start + 60_000}}""")!!
        second.repo.onPublishedInbox(published)
        runCurrent()
        assertEquals(listOf(true), second.phone.sent("hello").map { it.secure })
        second.repo.onPublishedInbox(published)
        runCurrent()
        assertEquals(1, second.phone.sent("hello").size)
    }

    // Suggested replies

    @Test
    fun suggestionsAreCleanedAndNeverStored() = runTest {
        val app = App(this)
        app.phone.answers["suggest"] = { """{"suggestions":[" generated one ","","generated one","${"x".repeat(401)}","two","three","four"],"new":1}""" }
        assertEquals(Outcome.Ok(listOf("generated one", "two", "three")), app.repo.suggest("c", "1", listOf("old", "older")))
        runCurrent()
        val request = app.phone.sent("suggest").single()
        assertEquals("c" to "1", request.text("chatId") to request.text("replyTo"))
        assertEquals("""["old","older"]""", request.params["avoid"].toString())
        assertFalse("generated" in disk())

        app.repo.suggest("c", PendingSend.LOCAL_PREFIX + "x")
        val plain = app.phone.sent("suggest").last()
        assertEquals("a message only the watch knows", setOf("account", "chatId"), plain.params.keys)
    }

    @Test
    fun suggestionsAreNeverAskedForTwice() = runTest {
        val app = App(this)
        for ((answer, failure) in listOf("!not_ready" to Failure.NotReady, "!not_allowed" to Failure.NotAllowed, "!internal" to Failure.Internal, "{}" to Failure.Internal)) {
            app.phone.requests.clear()
            app.phone.answers["suggest"] = { answer }
            val result = async { app.repo.suggest("c") }
            advanceTimeBy(120_000)
            assertEquals(Outcome.Failed(failure), result.await())
            assertEquals(answer, 1, app.phone.sent("suggest").size)
        }
        app.phone.requests.clear()
        app.phone.answers["suggest"] = { null }
        val silent = async { app.repo.suggest("c") }
        advanceTimeBy(120_000)
        assertEquals(Outcome.Failed(Failure.Timeout), silent.await())
        assertEquals(1, app.phone.sent("suggest").size)
    }

    @Test
    fun suggestionsThatArriveAfterTheLockHasGoneAreDropped() = runTest {
        val app = App(this)
        app.phone.answers["suggest"] = FakePhone.after(3_000, """{"suggestions":["generated"]}""")
        val result = async { app.repo.suggest("c") }
        advanceTimeBy(1_000)
        app.phone.secure = false
        advanceTimeBy(3_000)
        assertEquals(Outcome.Failed(Failure.ContentHidden), result.await())
    }

    // Account

    @Test
    fun everyRequestButTwoNamesTheAccount() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        listOf("pin", "react", "sendText", "image", "transcribe", "suggest").forEach { app.phone.answers[it] = { "{}" } }
        app.watch(app.repo.inbox(InboxFilter.Main))
        app.watch(app.repo.thread("c"))
        app.repo.pin("c", true)
        app.repo.react("c", "1", "+", false)
        app.repo.image("r", 100)
        app.repo.transcribe("c", "1")
        app.repo.suggest("c")
        app.repo.sendText("c", "hey")
        runCurrent()
        val (without, with) = app.phone.requests.partition { it.method in setOf("hello", "subscribe") }
        assertEquals("hello", app.phone.requests.first { it.method != "subscribe" }.method)
        assertTrue(without.all { it.text("account") == null })
        assertEquals(8, with.map { it.method }.toSet().size)
        assertTrue(with.all { it.text("account") == "acc" })
    }

    @Test
    fun signingOutOnThePhoneLeavesNothingOnTheWatch() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.phone.answers["messages"] = { thread(message("1", "hush")) }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.phone = Phone.Unreachable
        app.repo.sendText("c", "unsent")
        app.repo.sendVoice("c", Recording(File(root, "rec.ogg").apply { writeText("recorded") }, 1_000, listOf(1)))
        runCurrent()
        assertTrue(listOf("hush", "unsent", "recorded").all { it in disk() })

        app.phone.phone = Phone.Found("phone")
        app.phone.answers["pin"] = { "!signed_out" }
        app.phone.answers["hello"] = { "!signed_out" }
        val hellos = app.phone.sent("hello").size
        assertEquals(Outcome.Failed(Failure.SignedOut), app.repo.pin("c", true))
        runCurrent()
        assertEquals(Loaded<Inbox>(null, error = Failure.SignedOut), list.last())
        assertEquals(Loaded<Thread>(null, error = Failure.SignedOut), seen.last())
        listOf("hush", "unsent", "recorded", "secret").forEach { assertFalse(it, it in disk()) }
        assertNull(app.store.account)
        assertEquals(hellos + 1, app.phone.sent("hello").size)

        // Opening the list while nobody is signed in says so, too.
        val (unread, _) = app.watch(app.repo.inbox(InboxFilter.Unread))
        runCurrent()
        assertEquals(Loaded<Inbox>(null, error = Failure.SignedOut), unread.last())

        app.phone.answers["hello"] = { """{"account":"new"}""" }
        app.phone.answers["inbox"] = { inbox(chat("n"), account = "new") }
        app.repo.onPhoneChanged()
        runCurrent()
        assertEquals("n" to null, list.last().value!!.chats.single().id to list.last().error)
        assertEquals("new", app.phone.sent("inbox").last().text("account"))
        assertEquals("new", app.store.account)
    }

    @Test
    fun aPublishedSignOutRemovesTheAccountWithTheAppClosed() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("c")) }
        first.repo.refreshInbox(InboxFilter.Main)
        first.offline()
        first.repo.sendText("c", "unsent")
        first.repo.sendVoice("c", Recording(File(root, "rec.ogg").apply { writeText("recorded") }, 1_000, listOf(1)))
        runCurrent()
        first.kill()

        val app = App(this).offline()
        // Merely hidden: the user's own messages stay.
        app.repo.onPublishedInbox(Frame.wrap("""{"account":"acc","hidden":true,"unread":1,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertTrue(listOf("unsent", "recorded").all { it in disk() })
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"signedOut":true,"updatedAt":${start + 2}}""")!!)
        runCurrent()
        listOf("secret", "unsent", "recorded").forEach { assertFalse(it, it in disk()) }
        assertNull(app.store.account)
        assertFalse(app.waiting.last())
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        assertNull(list.lastOrNull()?.value)
    }

    @Test
    fun aLateListDoesNotBringBackAnAccountThatHasGone() = runTest {
        val app = App(this)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = start + 5))!!)
        runCurrent()
        app.phone.answers["hello"] = { "!signed_out" }
        app.phone.answers["pin"] = { "!signed_out" }
        app.repo.pin("a", true)
        runCurrent()
        assertNull(app.store.account)
        // The one it had already, delivered again, and one from before.
        for (at in listOf(start + 5, start + 4)) {
            app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = at))!!)
            assertNull(app.store.account)
            assertFalse("secret" in disk())
        }
        app.kill()

        val restarted = App(this)
        restarted.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = start + 5))!!)
        runCurrent()
        assertFalse("secret" in disk())
        restarted.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"signedOut":true,"updatedAt":${start + 9}}""")!!)
        restarted.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = start + 8))!!)
        assertNull(restarted.store.account)
        assertFalse("secret" in disk())
        restarted.repo.onPublishedInbox(Frame.wrap(inbox(chat("n"), at = start + 10, account = "new"))!!)
        assertEquals("new", restarted.store.account)
        assertEquals("n", restarted.store.inbox(InboxFilter.Main)!!.chats.single().id)
    }

    @Test
    fun aTimeFarAheadDoesNotLockTheWatchOut() = runTest {
        val app = App(this)
        fun list(id: String, at: Long) = Frame.wrap(inbox(chat(id), at = at))!!
        fun shown() = app.store.inbox(InboxFilter.Main)!!.chats.single().id
        app.repo.onPublishedInbox(list("a", start + 11 * 60_000))
        app.repo.onPublishedInbox(list("b", start))
        assertEquals("b", shown())
        // A clock that is a little ahead is still believed.
        app.repo.onPublishedInbox(list("c", start + 9 * 60_000))
        app.repo.onPublishedInbox(list("d", start + 1))
        assertEquals("c", shown())
    }

    @Test
    fun aGreetingFromBeforeAnAccountChangeIsAskedAgain() = runTest {
        val app = App(this)
        var owner = "acc"
        app.phone.answers["hello"] = { val answer = owner; kotlinx.coroutines.delay(1_000); """{"account":"$answer"}""" }
        app.phone.answers["inbox"] = { inbox(chat("n"), account = "new") }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        advanceTimeBy(500)
        owner = "new"
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("n"), at = start + 1, account = "new"))!!)
        app.repo.sendText("n", "for the new one")
        advanceTimeBy(5_000)
        assertEquals("new", app.store.account)
        assertEquals("n", list.last().value!!.chats.single().id)
        assertEquals("new", app.phone.sent("sendText").single().text("account"))
    }

    @Test
    fun aPhoneThatKeepsRefusingIsNotAskedInACircle() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { "!signed_out" }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        advanceTimeBy(10_000)
        assertEquals(Loaded<Inbox>(null, error = Failure.SignedOut), list.last())
        assertTrue(app.phone.requests.map { it.method }.toString(), app.phone.requests.size <= 8)

        app.phone.answers["inbox"] = { inbox(chat("a")) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        assertEquals("a" to null, list.last().value!!.chats.single().id to list.last().error)
    }

    @Test
    fun anotherAccountStartsEmpty() = runTest {
        val first = App(this)
        first.phone.answers["messages"] = { thread(message("1", "hush")) }
        first.phone.answers["inbox"] = { inbox(chat("a")) }
        first.repo.refreshInbox(InboxFilter.Main)
        first.watch(first.repo.thread("c"))
        runCurrent()
        first.phone.phone = Phone.Unreachable
        first.repo.sendText("c", "unsent")
        runCurrent()
        first.kill()

        val second = App(this)
        second.phone.answers["hello"] = { """{"account":"other"}""" }
        second.phone.answers["inbox"] = FakePhone.after(5_000, inbox(chat("n"), account = "other"))
        val (list, _) = second.watch(second.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertTrue(list.any { it.value?.chats?.firstOrNull()?.id == "a" })
        assertEquals(Loaded<Inbox>(null), list.last())
        listOf("secret", "hush", "unsent").forEach { assertFalse(it, it in disk()) }
        // The answer to the old account's request is dropped, the next one counts.
        advanceTimeBy(5_500)
        assertNull(list.last().value)
        advanceTimeBy(5_000)
        assertEquals("n", list.last().value!!.chats.single().id)
        assertTrue(second.phone.sent("sendText").isEmpty())
    }

    @Test
    fun aPublishedListOfAnotherAccountReplacesEverything() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a"), chat("b")) }
        app.phone.answers["messages"] = { thread(message("1", "hush")) }
        app.repo.refreshInbox(InboxFilter.Main)
        val (_, viewer) = app.watch(app.repo.thread("c"))
        runCurrent()
        viewer.cancel()
        advanceTimeBy(5_000)
        app.phone.phone = Phone.Unreachable
        app.repo.sendText("c", "unsent")
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), chat("n"), at = start + 1, account = "other"))!!)
        runCurrent()
        assertEquals(listOf("b", "n"), app.store.inbox(InboxFilter.Main)!!.chats.map { it.id })
        assertEquals("other", app.store.account)
        assertTrue(app.store.outbox().isEmpty())
        listOf("secret a", "hush", "unsent").forEach { assertFalse(it, it in disk()) }

    }

    @Test
    fun aPublishedListWithoutAnOwnerIsNotTakenOver() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a")) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        val nameless = Frame.wrap(inbox(chat("x"), at = start + 1, account = null))!!
        val before = app.phone.requests.size
        app.repo.onPublishedInbox(nameless)
        runCurrent()
        assertEquals(before, app.phone.requests.size)

        app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        val hellos = app.phone.sent("hello").size
        app.repo.onPublishedInbox(nameless)
        runCurrent()
        assertEquals(listOf("a"), app.store.inbox(InboxFilter.Main)!!.chats.map { it.id })
        assertEquals(hellos + 1, app.phone.sent("hello").size)
    }

    @Test
    fun anAnswerOfAnotherAccountStartsEmptyToo() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a")) }
        app.phone.answers["messages"] = { thread(message("1", "hush")) }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.answers["hello"] = { """{"account":"other"}""" }
        app.phone.answers["messages"] = { "!not_found" }
        app.phone.answers["inbox"] = { inbox(chat("n"), account = "other") }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        assertEquals(listOf("n"), list.last().value!!.chats.map { it.id })
        assertEquals("other", app.phone.sent("inbox").last().text("account"))
        assertTrue(app.phone.sent("inbox").size.toString(), app.phone.sent("inbox").size <= 4)
        listOf("secret a", "hush").forEach { assertFalse(it, it in disk()) }
    }

    @Test
    fun noNamesAtAGlanceSurvivesAFullListAndARestart() = runTest {
        val first = App(this)
        first.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 2, at = start + 1))!!)
        runCurrent()
        val redraws = first.redraws
        first.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 2, at = start + 2, glance = false))!!)
        runCurrent()
        assertEquals(redraws + 1, first.redraws)
        first.phone.answers["inbox"] = { inbox(chat("a"), chat("b"), unread = 2, at = start + 3, glance = false) }
        val (list, _) = first.watch(first.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertEquals(2, list.last().value!!.chats.size)
        assertEquals(redraws + 1, first.redraws)
        first.kill()

        App(this)
        runCurrent()
        assertFalse(WatchStore(root).inbox(InboxFilter.Main)!!.glance)
    }

    @Test
    fun aSwitchedOffPhoneShowsNoContentUntilItIsSwitchedOnAgain() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.phone.answers["messages"] = { thread(message("1", "hush")) }
        val (list, _) = app.watch(app.repo.inbox(InboxFilter.Main))
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        val normal = app.phone.answers.toMap()
        app.phone.answers["sendText"] = { "!disabled" }
        app.phone.answers["inbox"] = { "!disabled" }
        app.phone.answers["messages"] = { "!disabled" }
        app.repo.sendText("c", "unsent")
        runCurrent()
        assertEquals(Loaded<Inbox>(null, error = Failure.Disabled), list.last())
        assertEquals(Loaded<Thread>(null, error = Failure.Disabled), seen.last())
        assertFalse("hush" in disk())
        assertEquals("unsent", app.store.outbox().single().text)

        // The empty list of a switched-off phone is not a question of the watch lock.
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertEquals(Failure.Disabled, list.last().error)

        app.phone.answers.putAll(normal)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("c"), at = start + 2))!!)
        runCurrent()
        assertEquals("c" to null, list.last().value!!.chats.single().id to list.last().error)
        assertEquals("hush", seen.last().value!!.messages.first().text)
        assertNull(seen.last().error)
    }

    // Published inbox

    @Test
    fun aCompletePublishedListReplacesTheOldOne() = runTest {
        val app = App(this)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), chat("b"), unread = 1, at = start + 1))!!)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), at = start + 2))!!)
        assertEquals(listOf("b"), app.store.inbox(InboxFilter.Main)!!.chats.map { it.id })
        val tiles = app.tiles
        // The last chat was archived on the phone.
        app.repo.onPublishedInbox(Frame.wrap(inbox(at = start + 3))!!)
        assertTrue(app.store.inbox(InboxFilter.Main)!!.chats.isEmpty())
        assertEquals(tiles + 1, app.tiles)
    }

    @Test
    fun aPartOfTheListKeepsOnlyWhatFollowsIt() = runTest {
        val app = App(this)
        fun at(id: String, minute: Int, extra: String = "") =
            """{"id":"$id","title":"T$id","preview":"p","ts":${start + minute * 60_000}$extra}"""
        val pinned = ""","pinned":true"""
        val muted = ""","muted":true"""
        app.repo.onPublishedInbox(
            Frame.wrap(inbox(at("pin", 1, pinned), at("gone-pin", 2, pinned), at("x", 50), at("gone", 40), at("y", 30, muted), at("old", 20), at = start + 1))!!,
        )
        app.repo.onPublishedInbox(
            Frame.wrap(inbox(at("pin", 1, pinned), at("x", 50, muted), at("y", 30, muted), hasMore = true, at = start + 2))!!,
        )
        val stored = app.store.inbox(InboxFilter.Main)!!
        assertEquals(listOf("pin", "x", "y", "old"), stored.chats.map { it.id })
        // The tile takes nothing from beyond the published part.
        assertEquals(listOf("pin"), stored.recentChats().map { it.id })
    }

    @Test
    fun thePublishedInboxFeedsTheSurfacesOnlyWhenTheyChange() = runTest {
        val app = App(this)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 1))!!)
        assertEquals(1, app.redraws)
        runCurrent()
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 2))!!)
        assertEquals(1, app.redraws)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), unread = 9, at = start))!!)
        assertEquals(1, app.store.inbox(InboxFilter.Main)!!.unread)
        // Only the first one, because the phone had never heard about the lock.
        assertEquals(listOf("hello"), app.phone.requests.map { it.method })
    }

    @Test
    fun aSurfaceIsDrawnAgainOnlyForAVisibleChangeAlsoAfterARestart() = runTest {
        val first = App(this)
        first.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 1))!!)
        runCurrent()
        assertEquals(1 to 1, first.tiles to first.complications)
        first.kill()

        val app = App(this)
        val muted = chat("m", ""","muted":true""")
        // A muted chat and a field that only the app shows.
        app.repo.onPublishedInbox(
            Frame.wrap(inbox(chat("a", ""","canSend":true"""), muted, unread = 1, at = start + 2))!!,
        )
        assertEquals(0, app.redraws)
        // The tile with rows does not show the total.
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), muted, unread = 2, at = start + 3))!!)
        assertEquals(0 to 1, app.tiles to app.complications)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), chat("a"), muted, unread = 2, at = start + 4))!!)
        assertEquals(1 to 1, app.tiles to app.complications)
        assertTrue(app.phone.requests.isEmpty())
        assertFalse("secret" in File(root, "content/drawn").readText())
    }

    @Test
    fun hidingAndWipingAlwaysDrawBothSurfaces() = runTest {
        val app = App(this)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 1))!!)
        runCurrent()
        val hidden = Frame.wrap("""{"account":"acc","hidden":true,"unread":1,"updatedAt":${start + 60_000}}""")!!
        app.repo.onPublishedInbox(hidden)
        runCurrent()
        // Once, although the number has stayed the same.
        assertEquals(2 to 2, app.tiles to app.complications)
        app.repo.onPublishedInbox(hidden)
        runCurrent()
        assertEquals(2, app.redraws)

        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 70_000))!!)
        app.phone.answers["pin"] = { "!signed_out" }
        app.repo.pin("a", true)
        runCurrent()
        assertEquals(4 to 3, app.tiles to app.complications)
        assertFalse("secret" in disk())
    }

    @Test
    fun aLockRemovedWhileTheAppWasNotRunningIsDrawn() = runTest {
        val first = App(this)
        first.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), unread = 1, at = start + 1))!!)
        runCurrent()
        first.kill()
        val app = App(this)
        app.phone.secure = false
        runCurrent()
        assertEquals(1 to 1, app.tiles to app.complications)
        assertFalse("secret" in disk())
    }

    @Test
    fun unchangedFilesAreNotWrittenAgain() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("a"), unread = 1) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        val files = listOf("content/inbox-main.json", "content/hello.json", "content/drawn", "secure", "account").map { File(root, it) }
        files.forEach { assertTrue(it.name, it.setLastModified(1_000)) }
        app.kill()

        val restarted = App(this)
        restarted.phone.answers["inbox"] = { inbox(chat("a"), unread = 1, at = start + 5) }
        restarted.watch(restarted.repo.inbox(InboxFilter.Main))
        runCurrent()
        assertEquals(1, restarted.phone.sent("inbox").size)
        files.forEach { assertEquals(it.name, 1_000L, it.lastModified()) }
    }

    @Test
    fun aPublishedListThatIsAlreadyShownIsNotAskedForAgain() = runTest {
        val app = App(this)
        val private = chat("p", ""","ephemeral":true""")
        app.phone.answers["inbox"] = { inbox(chat("a"), private, unread = 1) }
        app.watch(app.repo.inbox(InboxFilter.Main))
        runCurrent()
        val asked = app.phone.sent("inbox").size
        val withoutPreview = private.replace("secret p", "")
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), withoutPreview, unread = 1, at = start + 1))!!)
        runCurrent()
        assertEquals(asked, app.phone.sent("inbox").size)
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), chat("a"), withoutPreview, unread = 2, at = start + 2))!!)
        runCurrent()
        assertEquals(asked + 1, app.phone.sent("inbox").size)
    }

    @Test
    fun aWatchWithoutALockAsksOnlyOnceWhetherContentIsAllowed() = runTest {
        val first = App(this)
        first.phone.secure = false
        first.phone.answers["inbox"] = { inbox(chat("a")) }
        first.repo.onPublishedInbox(Frame.wrap(inbox(chat("a"), at = start + 1))!!)
        runCurrent()
        assertEquals(1, first.phone.sent("inbox").size)
        first.kill()

        val app = App(this)
        app.phone.secure = false
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("b"), at = start + 2))!!)
        runCurrent()
        assertTrue(app.phone.requests.isEmpty())
        assertEquals("b", app.store.inbox(InboxFilter.Main)!!.chats.first().id)
    }

    // Sending

    @Test
    fun aSentMessageIsReplacedInOneStep() = runTest {
        val app = App(this)
        var real = thread(message("1", "hi"))
        app.phone.answers["messages"] = { real }
        app.phone.answers["sendText"] = { request ->
            val sent = message("2", "hey", own = true, extra = ""","actionId":"${request.text("actionId")}"""")
            real = thread(message("1", "hi"), sent)
            """{"state":"sent"}"""
        }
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
    fun withoutAPhoneItWaitsAndRetryUsesTheSameAction() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.phone.phone = Phone.Unreachable
        app.repo.sendText("c", "hey")
        runCurrent()
        val pending = seen.last().value!!.messages.last()
        assertEquals("waiting", pending.status)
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
        advanceTimeBy(53_000)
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
        assertEquals(PendingSend.WAITING, pending.state)
        assertTrue(pending.waveform.size <= 100 && pending.waveform.max() <= 1024)
        assertEquals(Outcome.Ok(VoiceAudio.Stored(File(pending.file!!))), app.repo.voiceAudio("c", pending.localId))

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
    fun anOwnMessageWithoutTheActionIdSettlesNothing() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.repo.sendText("c", "hey")
        advanceTimeBy(53_000)
        app.phone.answers["messages"] = { thread(message("1", "hi"), message("2", "hey", own = true, ts = start + 1_000)) }
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        advanceTimeBy(200_000)
        assertEquals(1, seen.last().shown().count { it.second == "unconfirmed" })
        assertEquals("hey", app.store.outbox().single().text)
    }

    @Test
    fun aMessageDeletedOnThePhoneIsDroppedWithItsRecording() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["sendVoice"] = { """{"state":"queued"}""" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        val recording = File(root, "rec.ogg").apply { writeText("voice") }
        assertEquals(Outcome.Ok(Unit), app.repo.sendVoice("c", Recording(recording, 1_000, listOf(1))))
        runCurrent()
        val pending = app.store.outbox().single()
        assertTrue(File(pending.file!!).exists())

        // Gone from the phone without a word: not known, until the retry tells.
        advanceTimeBy(70_000)
        app.event("""{"v":1,"type":"chat","chatId":"c"}""")
        runCurrent()
        assertEquals(pending.localId to "unconfirmed", seen.last().shown().last())
        app.phone.answers["sendVoice"] = { """{"state":"cancelled"}""" }
        app.repo.retry("c", pending.localId)
        runCurrent()
        assertEquals(listOf("1"), seen.last().value!!.messages.map { it.id })
        assertTrue(app.store.outbox().isEmpty())
        assertFalse(File(pending.file).exists())
    }

    @Test
    fun whatCannotBeStoredIsNotSent() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        // A file cannot replace a folder that is not empty.
        File(root, "outbox.json/x").mkdirs()
        val recording = File(root, "rec.ogg").apply { writeText("voice") }
        assertEquals(Outcome.Failed(Failure.Internal), app.repo.sendText("c", "hey"))
        assertEquals(Outcome.Failed(Failure.Internal), app.repo.sendVoice("c", Recording(recording, 1_000, listOf(1))))
        runCurrent()
        assertEquals("voice", recording.readText())
        assertEquals(1, seen.last().value!!.messages.size)
        assertTrue(app.phone.requests.none { it.method.startsWith("send") })
        assertTrue(File(root, "voice").list().orEmpty().isEmpty())
    }

    @Test
    fun aScreenThatClosesDoesNotStopASend() = runTest {
        val app = App(this)
        app.phone.answers["sendText"] = { """{"state":"sent"}""" }
        launch(start = CoroutineStart.UNDISPATCHED) { app.repo.sendText("c", "hey") }.cancel()
        runCurrent()
        assertEquals("hey", app.phone.sent("sendText").single().text("text"))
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

    // Waiting for the phone

    private fun App.offline() = apply { phone.phone = Phone.Unreachable }

    @Test
    fun whatNeverLeftGoesOutInOrderWhenThePhoneIsBack() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["sendText"] = { """{"state":"sent"}""" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        assertEquals(listOf(false), app.waiting)
        app.offline()
        app.repo.sendText("c", "one", replyTo = "1")
        app.repo.sendText("c", "two")
        runCurrent()
        assertEquals(listOf("waiting", "waiting"), seen.last().value!!.messages.drop(1).map { it.status })
        assertEquals(listOf(false, true), app.waiting)
        val ids = app.store.outbox().map { it.actionId }
        advanceTimeBy(60_000)
        assertTrue(app.phone.sent("sendText").isEmpty())

        app.phone.phone = Phone.Found("phone")
        app.phone.changes.emit(Unit)
        runCurrent()
        assertEquals(listOf("one", "two"), app.phone.sent("sendText").map { it.text("text") })
        assertEquals(ids, app.phone.sent("sendText").map { it.text("actionId") })
        assertEquals(listOf("sent", "sent"), seen.last().value!!.messages.drop(1).map { it.status })
        assertEquals(listOf(false, true, false), app.waiting)
    }

    @Test
    fun itGoesOutWithTheAppClosedAndInANewProcess() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("c")) }
        first.repo.refreshInbox(InboxFilter.Main)
        first.offline()
        val recording = File(root, "rec.ogg").apply { writeText("voice") }
        first.repo.sendText("c", "one")
        first.repo.sendVoice("c", Recording(recording, 1_000, listOf(1)))
        runCurrent()
        val ids = first.store.outbox().map { it.actionId }
        first.kill()

        val second = App(this).offline()
        runCurrent()
        // The listener that started this process must not be switched off under it.
        assertEquals(listOf(true), second.waiting)
        assertTrue(second.phone.requests.isEmpty())
        second.phone.phone = Phone.Found("phone")
        second.phone.answers["sendText"] = { """{"state":"sent"}""" }
        second.phone.answers["sendVoice"] = { """{"state":"sent"}""" }
        second.repo.onPhoneBack()
        assertEquals(listOf("hello", "sendText", "sendVoice"), second.phone.requests.map { it.method })
        assertEquals(ids, second.phone.requests.drop(1).map { it.text("actionId") })
        assertEquals("voice", String(second.phone.files.values.single()))
        runCurrent()
        assertEquals(listOf(true, false), second.waiting)
        assertTrue(second.store.outbox().all { it.state == PendingSend.SENT })
    }

    @Test
    fun aSendCutOffBeforeItLeftGoesOutAndOneCutOffLaterDoesNot() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        app.kill()
        fun stored(id: String, left: Boolean) =
            PendingSend(id, "c", start, account = "acc", text = id, state = PendingSend.SENDING, left = left)
        WatchStore(root).saveOutbox(listOf(stored("left", true), stored("kept", false)))

        val restarted = App(this)
        restarted.phone.answers["sendText"] = { """{"state":"sent"}""" }
        runCurrent()
        assertEquals(listOf("kept"), restarted.phone.sent("sendText").map { it.text("text") })
        assertEquals(PendingSend.UNCONFIRMED, restarted.store.outbox().single { it.actionId == "left" }.state)
    }

    @Test
    fun itIsMarkedBeforeItLeaves() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.repo.refreshInbox(InboxFilter.Main)
        var marked = false
        app.phone.answers["sendText"] = { marked = app.store.outbox().single().left; """{"state":"sent"}""" }
        app.repo.sendText("c", "hey")
        runCurrent()
        assertTrue(marked)
    }

    @Test
    fun waitingEndsAfterADay() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["sendText"] = { """{"state":"sent"}""" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.offline()
        app.repo.sendText("c", "old news")
        advanceTimeBy(23 * 60 * 60_000L)
        app.phone.changes.emit(Unit)
        runCurrent()
        assertEquals("waiting", seen.last().value!!.messages.last().status)
        advanceTimeBy(60 * 60_000L + 1)
        app.phone.phone = Phone.Found("phone")
        app.phone.changes.emit(Unit)
        runCurrent()
        assertEquals("failed", seen.last().value!!.messages.last().status)
        assertTrue(app.phone.sent("sendText").isEmpty())
        assertFalse(app.waiting.last())
    }

    @Test
    fun theFirstWakeUpAfterADayEndsTheWaitingAndTheListening() = runTest {
        suspend fun App.fill() = apply {
            phone.answers["inbox"] = { inbox(chat("c")) }
            repo.refreshInbox(InboxFilter.Main)
            offline()
            repo.sendText("c", "old news")
            runCurrent()
            assertEquals(listOf(false, true), waiting)
        }
        val day = 24 * 60 * 60_000L + 1

        // The process was only frozen; whatever wakes it is enough.
        val frozen = App(this).fill()
        advanceTimeBy(day)
        frozen.event("""{"v":1,"type":"inbox"}""")
        assertEquals(PendingSend.FAILED, frozen.store.outbox().single().state)
        assertFalse(frozen.waiting.last())
        frozen.kill()
        root.deleteRecursively()

        // A new process, started by the phone's return.
        val ended = App(this).fill()
        ended.kill()
        advanceTimeBy(day)
        val restarted = App(this)
        restarted.phone.answers["sendText"] = { """{"state":"sent"}""" }
        restarted.repo.onPhoneBack()
        assertEquals(PendingSend.FAILED, restarted.store.outbox().single().state)
        assertFalse(restarted.waiting.last())
        assertTrue(restarted.phone.sent("sendText").isEmpty())
    }

    @Test
    fun aSendCutOffBeforeItLeftDoesNotStartItsDayAgain() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        app.kill()
        WatchStore(root).saveOutbox(listOf(PendingSend("cut-off-action", "c", start, account = "acc", text = "old news")))
        advanceTimeBy(24 * 60 * 60_000L + 1)
        val restarted = App(this)
        restarted.repo.onPhoneBack()
        assertTrue(restarted.phone.sent("sendText").isEmpty())
        assertEquals(PendingSend.FAILED, restarted.store.outbox().single().state)
    }

    private suspend fun App.leaveRecordings(count: Int) {
        phone.answers["inbox"] = { inbox(chat("c")) }
        repo.refreshInbox(InboxFilter.Main)
        offline()
        repeat(count) {
            repo.sendVoice("c", Recording(File(root, "rec$it.ogg").apply { writeText("voice") }, 1_000, listOf(1)))
        }
    }

    @Test
    fun theReturnOfThePhoneHoldsUntilASlowRecordingIsSettled() = runTest {
        App(this).run { leaveRecordings(1); runCurrent(); kill() }
        val app = App(this)
        app.phone.fileMs = 75_000
        app.phone.answers["sendVoice"] = FakePhone.after(75_000, """{"state":"sent"}""")
        val held = async { app.repo.onPhoneBack() }
        advanceTimeBy(149_000)
        assertFalse(held.isCompleted)
        advanceTimeBy(2_000)
        assertTrue(held.isCompleted)
        assertEquals(PendingSend.SENT, app.store.outbox().single().state)
    }

    @Test
    fun theReturnOfThePhoneHoldsNothingWithoutAReasonAndNeverForGood() = runTest {
        val idle = App(this)
        val before = testScheduler.currentTime
        idle.repo.onPhoneBack()
        assertEquals(before, testScheduler.currentTime)
        idle.kill()

        App(this).run { leaveRecordings(4); runCurrent(); kill() }
        val app = App(this)
        app.phone.fileMs = 75_000
        val held = async { app.repo.onPhoneBack() }
        advanceTimeBy(5 * 60_000)
        assertTrue(held.isCompleted)
        assertEquals(4, app.store.outbox().size)
    }

    @Test
    fun aStartingPhoneIsAskedAgainForASend() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        var calls = 0
        app.phone.answers["sendText"] = { if (calls++ == 0) "!not_ready" else """{"state":"sent"}""" }
        app.watch(app.repo.thread("c"))
        runCurrent()
        app.repo.sendText("c", "hey")
        advanceTimeBy(5_100)
        assertEquals(1, app.phone.sent("sendText").map { it.text("actionId") }.toSet().size)
        assertEquals(PendingSend.SENT, app.store.outbox().single().state)
    }

    @Test
    fun aPhoneThatNeedsLongToStartGetsItWithTheNextSubscription() = runTest {
        val app = App(this)
        app.phone.answers["hello"] = { "!not_ready" }
        app.phone.answers["sendText"] = { """{"state":"sent"}""" }
        app.watch(app.repo.thread("c"))
        app.repo.sendText("c", "hey")
        advanceTimeBy(60_000)
        assertTrue(app.phone.sent("sendText").isEmpty())
        app.phone.answers["hello"] = { """{"account":"acc"}""" }
        advanceTimeBy(30_000)
        assertEquals(1, app.phone.sent("sendText").size)
    }

    @Test
    fun aWaitingMessageIsOnlyEverSentForItsAccount() = runTest {
        val first = App(this)
        first.phone.answers["inbox"] = { inbox(chat("c")) }
        first.repo.refreshInbox(InboxFilter.Main)
        first.offline()
        first.repo.sendText("c", "for acc only")
        runCurrent()
        assertEquals("acc", first.store.outbox().single().account)
        first.kill()

        val second = App(this)
        second.phone.answers["hello"] = { """{"account":"other"}""" }
        second.phone.answers["sendText"] = { """{"state":"sent"}""" }
        advanceTimeBy(20_000)
        assertTrue(second.phone.sent("sendText").isEmpty())
        assertFalse("for acc only" in disk())
        second.kill()

        // A leftover of the first account beside the mark of the second one.
        WatchStore(root).saveOutbox(listOf(PendingSend("old-action", "c", start, account = "acc", text = "left over", state = PendingSend.WAITING)))
        val third = App(this)
        third.phone.answers["hello"] = { """{"account":"other"}""" }
        advanceTimeBy(20_000)
        third.repo.onPhoneBack()
        assertTrue(third.phone.sent("sendText").isEmpty())
    }

    @Test
    fun aSendThatOutlivesItsAccountLeavesNothingBehind() = runTest {
        val app = App(this)
        app.phone.answers["inbox"] = { inbox(chat("c")) }
        app.repo.refreshInbox(InboxFilter.Main)
        runCurrent()
        // Pressed just before the account changes, stored just after.
        val send = async(start = CoroutineStart.UNDISPATCHED) { app.repo.sendText("c", "of the old account") }
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("n"), at = start + 1, account = "other"))!!)
        assertEquals(Outcome.Failed(Failure.Internal), send.await())
        advanceTimeBy(60_000)
        assertFalse("of the old account" in disk())
        assertTrue(app.phone.sent("sendText").isEmpty())
    }

    // Replies

    @Test
    fun aReplyKeepsItsMessageAndNetworkAlsoAfterARestart() = runTest {
        val first = App(this)
        val merged = chat("c", ""","networks":["messenger","whatsapp"],"sendVia":"messenger","voice":"aac"""")
        first.phone.answers["inbox"] = { inbox(merged) }
        first.phone.answers["messages"] = {
            thread(message("1", "quoted words", extra = ""","sender":"Anna","network":"whatsapp","voice":"opus""""), chat = merged)
        }
        first.repo.refreshInbox(InboxFilter.Main)
        first.watch(first.repo.thread("c"))
        runCurrent()
        first.offline()
        val recording = File(root, "rec.ogg").apply { writeText("voice") }
        first.repo.sendVoice("c", Recording(recording, 1_000, listOf(1)), replyTo = "1")
        first.repo.sendText("c", "text", replyTo = "1")
        first.repo.sendText("c", "new")
        runCurrent()
        first.kill()

        // The message is no longer on the page that the watch has now.
        val second = App(this).offline()
        second.store.saveThread("c", Thread(Chat("c", "Tc", sendVia = "messenger"), listOf(Message("9", text = "later"))))
        val (seen, _) = second.watch(second.repo.thread("c"))
        runCurrent()
        val pending = seen.last().value!!.messages.drop(1)
        assertEquals(listOf("whatsapp", "whatsapp", "messenger"), pending.map { it.network })
        assertEquals(listOf("quoted words", "quoted words", null), pending.map { it.replyTo?.text })

        second.phone.phone = Phone.Found("phone")
        second.phone.answers["sendVoice"] = { """{"state":"sent"}""" }
        second.phone.answers["sendText"] = { """{"state":"sent"}""" }
        second.repo.onPhoneBack()
        assertEquals("1", second.phone.sent("sendVoice").single().text("replyTo"))
        assertEquals(listOf("1", null), second.phone.sent("sendText").map { it.text("replyTo") })
    }

    @Test
    fun aRecordingThatDoesNotFitTheNetworkIsNotTriedAgain() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "hi")) }
        app.phone.answers["sendVoice"] = { "!unsupported" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        app.repo.sendVoice("c", Recording(File(root, "rec.ogg").apply { writeText("voice") }, 1_000, listOf(1)), replyTo = "1")
        runCurrent()
        val failed = seen.last().value!!.messages.last()
        assertEquals("failed" to false, failed.status to failed.canRetry)
        app.repo.retry("c", failed.id)
        advanceTimeBy(60_000)
        assertEquals(1, app.phone.sent("sendVoice").size)
    }

    // Routes

    private fun merged(route: String, via: String) =
        chat("c", ""","networks":["messenger","whatsapp"],"canSend":true,"sendVia":"$via","route":"$route"""")

    @Test
    fun aMessageKeepsTheRouteTheUserSawAlsoAfterARestart() = runTest {
        val first = App(this)
        first.phone.answers["messages"] = { thread(message("1", "hi"), chat = merged("w1", "messenger")) }
        first.phone.answers["inbox"] = { inbox(merged("w1", "messenger")) }
        first.repo.refreshInbox(InboxFilter.Main)
        first.watch(first.repo.thread("c"))
        runCurrent()
        first.offline()
        first.repo.sendText("c", "taken from the chat")
        // The recording was started on another route than the chat has now.
        first.repo.sendVoice("c", Recording(File(root, "rec.ogg").apply { writeText("voice") }, 1_000, listOf(1)), route = "w0")
        first.repo.sendText("c", "a reply", replyTo = "1", route = "w1")
        runCurrent()
        first.kill()

        val second = App(this)
        second.phone.answers["messages"] = { thread(message("1", "hi"), chat = merged("w2", "whatsapp")) }
        second.phone.answers["inbox"] = { inbox(merged("w2", "whatsapp")) }
        second.phone.answers["sendText"] = { "!not_allowed" }
        second.phone.answers["sendVoice"] = { "!not_allowed" }
        val (seen, _) = second.watch(second.repo.thread("c"))
        runCurrent()
        val texts = second.phone.sent("sendText")
        assertEquals(listOf("w1", null), texts.map { it.text("route") })
        assertEquals(listOf(null, "1"), texts.map { it.text("replyTo") })
        assertEquals("w0", second.phone.sent("sendVoice").single().text("route"))
        val failed = seen.last().value!!.messages.drop(1)
        assertEquals(listOf("failed", "failed", "failed"), failed.map { it.status })
        assertEquals(listOf("messenger", null), failed.take(2).map { it.network })
        assertEquals("1", failed.last().replyToId)

        // The user's own retry goes nowhere else either.
        second.repo.retry("c", failed.first().id)
        runCurrent()
        assertEquals("w1", second.phone.sent("sendText").last().text("route"))
        second.repo.sendText("c", "new")
        runCurrent()
        assertEquals("w2", second.phone.sent("sendText").last().text("route"))
    }

    // Reminders

    @Test
    fun aReminderWithoutAnAnswerKeepsItsActionId() = runTest {
        val app = App(this)
        val due = start + 60 * 60_000
        val first = async { app.repo.remind("c", due) }
        advanceTimeBy(53_000)
        assertEquals(Outcome.Failed(Failure.Timeout), first.await())
        app.offline()
        app.repo.remind("c", due)
        app.phone.phone = Phone.Found("phone")
        app.phone.answers["remind"] = { "{}" }
        app.repo.remind("c", due)
        app.repo.remind("c", due + 1)
        app.repo.remind("c", due)
        val ids = app.phone.sent("remind").map { it.text("actionId") }
        assertEquals(4, ids.size)
        assertEquals(ids[0], ids[1])
        // Another time, and the same time once the first one is certain, are new wishes.
        assertEquals(3, ids.toSet().size)
    }

    // Missed events

    @Test
    fun aLostEventIsNoticedWithTheNextSubscription() = runTest {
        val app = App(this)
        var rev = "r1"
        app.phone.answers["subscribe"] = { """{"rev":"$rev"}""" }
        app.phone.answers["messages"] = { thread(message("1", "at $rev")).dropLast(1) + ""","rev":"$rev"}""" }
        val (seen, _) = app.watch(app.repo.thread("c"))
        runCurrent()
        advanceTimeBy(80_000)
        assertEquals(1, app.phone.sent("messages").size)
        rev = "r2"
        advanceTimeBy(75_000)
        assertEquals(2, app.phone.sent("messages").size)
        assertEquals("at r2", seen.last().value!!.messages.single().text)
        advanceTimeBy(75_000)
        assertEquals(2, app.phone.sent("messages").size)
        assertFalse("\"rev\"" in disk())

        // A phone that does not say it is not asked more often.
        app.phone.answers["subscribe"] = { "{}" }
        advanceTimeBy(160_000)
        assertEquals(2, app.phone.sent("messages").size)
    }

    @Test
    fun aLostEventOfTheListIsNoticedToo() = runTest {
        val app = App(this)
        var rev = "r1"
        app.phone.answers["subscribe"] = { """{"rev":"$rev"}""" }
        app.phone.answers["inbox"] = { inbox(chat("a")).dropLast(1) + ""","rev":"$rev"}""" }
        app.watch(app.repo.inbox(InboxFilter.Main))
        app.watch(app.repo.inbox(InboxFilter.Unread))
        advanceTimeBy(80_000)
        assertEquals(2, app.phone.sent("inbox").size)
        rev = "r2"
        advanceTimeBy(160_000)
        assertEquals(4, app.phone.sent("inbox").size)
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
    fun theSameImageIsNotFetchedTwiceAtOnce() = runTest {
        val app = App(this)
        val data = Base64.getEncoder().encodeToString(ByteArray(10) { 5 })
        app.phone.answers["image"] = FakePhone.after(1_000, """{"data":"$data"}""")
        val first = async { app.repo.image("r", 80) }
        val second = async { app.repo.image("r", 80) }
        runCurrent()
        assertEquals(1, app.phone.sent("image").size)
        // The row that asked first is scrolled away: the other one still gets its picture.
        first.cancel()
        assertEquals(10, second.await()!!.size)
        assertEquals(10, app.repo.image("r", 80)!!.size)
        assertEquals(2, app.phone.sent("image").size)
    }

    @Test
    fun theFirstPictureOfAChatOnTheTileIsDrawn() = runTest {
        val app = App(this)
        val data = Base64.getEncoder().encodeToString(ByteArray(10) { 5 })
        app.phone.answers["image"] = { """{"data":"$data"}""" }
        app.repo.onPublishedInbox(Frame.wrap(inbox(chat("a", ""","avatar":"face""""), at = start + 1))!!)
        runCurrent()
        app.repo.image("other", 76)
        runCurrent()
        assertEquals(1 to 1, app.tiles to app.complications)
        app.repo.image("face", 76)
        app.repo.image("face", 480)
        runCurrent()
        assertEquals(2 to 1, app.tiles to app.complications)
    }

    @Test
    fun aFullImageCacheDropsTheOldest() {
        val store = WatchStore(root, imageBytes = 1_000)
        val folder = File(root, "content/images")
        repeat(12) { index ->
            store.saveImage("r$index", 80, ByteArray(100) { index.toByte() })
            folder.listFiles()!!.filter { it.lastModified() > 1_000_000 }.forEach { it.setLastModified(1_000L * (index + 1)) }
        }
        assertTrue(folder.listFiles()!!.sumOf { it.length() } <= 1_000)
        assertNull(store.image("r0", 80))
        assertEquals(100, store.image("r11", 80)!!.size)
        assertTrue(store.hasImage("r11"))
        assertFalse(store.hasImage("r0"))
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
            val result = async { app.repo.voiceAudio("c", message) }
            val id = asked.await()
            if (!fileFirst) advanceTimeBy(700)
            app.receive(id, wire("sound"))
            val audio = (result.await() as Outcome.Ok).value as VoiceAudio.Stored
            assertEquals("sound", audio.file.readText())
        }
        assertNull(app.repo.mediaReader("unknown-request"))
    }

    @Test
    fun soundOfADisappearingChatStaysInMemory() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "v"), chat = chat("e", ""","ephemeral":true""")) }
        app.phone.answers["media"] = { """{"mime":"audio/ogg"}""" }
        app.watch(app.repo.thread("e"))
        runCurrent()
        val result = async { app.repo.voiceAudio("e", "1") }
        runCurrent()
        app.receive(app.phone.sent("media").last().id, wire("sound"))
        assertEquals("sound", String(((result.await() as Outcome.Ok).value as VoiceAudio.InMemory).bytes))
        assertFalse("sound" in disk())

        val huge = async { app.repo.voiceAudio("e", "1") }
        runCurrent()
        val header = ByteArrayOutputStream().also { DataOutputStream(it).writeLong(9L * 1024 * 1024) }.toByteArray()
        app.receive(app.phone.sent("media").last().id, header)
        assertEquals(Outcome.Failed(Failure.TooLarge), huge.await())
    }

    @Test
    fun aFileThatArrivesAfterHidingIsNotKept() = runTest {
        val app = App(this)
        app.phone.answers["messages"] = { thread(message("1", "v")) }
        app.watch(app.repo.thread("c"))
        runCurrent()
        val player = launch { app.repo.voiceAudio("c", "1") }
        runCurrent()
        val id = app.phone.sent("media").single().id
        val read = app.repo.mediaReader(id)!!
        player.cancel()
        app.phone.answers["messages"] = { "!content_hidden" }
        app.repo.onPublishedInbox(Frame.wrap("""{"hidden":true,"updatedAt":${start + 1}}""")!!)
        runCurrent()
        assertEquals(Outcome.Failed(Failure.ContentHidden), read(ByteArrayInputStream(wire("sound"))))
        assertFalse("sound" in disk())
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
