// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.file.Files
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class WearBridgeLogicTest {
    private val directory = Files.createTempDirectory("wear").toFile()
    private val action = "0123-abcd_XYZ"

    @After
    fun clean() {
        directory.deleteRecursively()
    }

    // Requests

    @Test
    fun onlyOwnPathsAndSafeNames() {
        assertEquals(action, WearPaths.voiceActionId("/chatloom/v1/voice/$action"))
        for (bad in listOf("", "short", "../../../databases/x", "aaaaaaaa/b", "a".repeat(65), "aaaaaaaa.ogg", "aaaaaaaa\n")) {
            assertNull(bad, WearPaths.voiceActionId("/chatloom/v1/voice/$bad"))
        }
        assertNull(WearPaths.voiceActionId("/other/$action"))
    }

    @Test
    fun aFilePathFromTheWatchIsAlwaysDropped() {
        val evil = """{"v":1,"id":"r1","method":"sendVoice","params":{"actionId":"$action","filePath":"/data/x","replyTo":"m1","text":"zażółć"}}"""
        val request = WearRequest.parse(evil)!!
        assertTrue(request.isVoice)
        assertEquals(action, request.actionId)
        assertFalse(JSONObject(request.json()).getJSONObject("params").has("filePath"))
        val own = JSONObject(request.json("/cache/ours")).getJSONObject("params")
        assertEquals("/cache/ours", own.getString("filePath"))
        assertEquals("zażółć", own.getString("text"))
        assertEquals("m1", own.getString("replyTo"))

        val other = WearRequest.parse(evil.replace("sendVoice", "sendText"))!!
        assertFalse(JSONObject(other.json()).getJSONObject("params").has("filePath"))
    }

    @Test
    fun refusesWhatIsNotARequest() {
        for (bad in listOf("", "[]", "{", "{}", """{"id":"","method":"x"}""", """{"id":"a"}""", """{"id":"a","method":"${"m".repeat(40)}"}""")) {
            assertNull(bad, WearRequest.parse(bad))
        }
        val error = JSONObject(WearRequest.error("r1", "not_ready"))
        assertEquals("r1", error.getString("id"))
        assertFalse(error.getBoolean("ok"))
        assertEquals("not_ready", error.getString("error"))
    }

    @Test
    fun framesRoundTrip() {
        val long = """{"text":"${"ąb ".repeat(9_000)}"}"""
        assertEquals(long, WearFrame.unwrap(WearFrame.wrap(long)!!))
        assertNull(WearFrame.unwrap(byteArrayOf(1, 5, 5)))
        assertNull(WearFrame.unwrap(ByteArray(WearFrame.MAX_BYTES + 1)))
    }

    // Files for the watch

    @Test
    fun noFileLeavesAfterAnError() {
        val media = WearMediaRequests()
        assertFalse(media.claim("n", "r1"))
        media.asked("n", "r1")
        media.answered("n", "r1", ok = false)
        assertFalse(media.claim("n", "r1"))
        assertFalse(media.mayLeave("n", "r1"))

        // Claimed, but still waiting for a thread or for its channel.
        media.asked("n", "r2")
        assertTrue(media.claim("n", "r2"))
        media.answered("n", "r2", ok = false)
        assertFalse(media.mayLeave("n", "r2"))
        assertFalse(media.started("n", "r2") { })

        // Already on its way.
        var closed = 0
        media.asked("n", "r3")
        assertTrue(media.claim("n", "r3"))
        assertTrue(media.started("n", "r3") { closed++ })
        media.answered("n", "r3", ok = false)
        assertEquals(1, closed)

        // Written, but the answer has not been given yet.
        media.asked("n", "r4")
        assertTrue(media.claim("n", "r4"))
        assertTrue(media.started("n", "r4") { closed++ })
        media.ended("n", "r4")
        media.answered("n", "r4", ok = false)
        assertEquals(2, closed)
    }

    @Test
    fun aChangeOfTheRulesStopsEverythingAskedForBefore() {
        val media = WearMediaRequests()
        val closed = mutableListOf<String>()
        media.asked("n", "open")
        media.asked("n", "claimed")
        assertTrue(media.claim("n", "claimed"))
        for (id in listOf("writing", "written")) {
            media.asked("n", id)
            assertTrue(media.claim("n", id))
            assertTrue(media.started("n", id) { closed += id })
        }
        media.ended("n", "written")
        media.refuseAll()
        assertEquals(setOf("writing", "written"), closed.toSet())
        assertFalse(media.claim("n", "open"))
        assertFalse(media.mayLeave("n", "claimed"))
        assertFalse(media.started("n", "claimed") { closed += "claimed" })
        // The answers of those requests change nothing any more, and new requests are not affected.
        media.answered("n", "writing", ok = true)
        assertFalse(media.mayLeave("n", "writing"))
        media.asked("n", "later")
        assertTrue(media.claim("n", "later"))
    }

    @Test
    fun aGoodAnswerLetsAStartedFileFinishButNoOtherOneStart() {
        val media = WearMediaRequests()
        var closed = 0
        media.asked("n", "r1")
        assertFalse(media.claim("other", "r1"))
        assertTrue(media.claim("n", "r1"))
        assertFalse(media.claim("n", "r1"))
        media.answered("n", "r1", ok = true)
        assertTrue(media.mayLeave("n", "r1"))
        assertTrue(media.started("n", "r1") { closed++ })
        media.refuseAll()
        assertEquals(1, closed)
        assertFalse(media.mayLeave("n", "r1"))

        media.asked("n", "r2")
        media.answered("n", "r2", ok = true)
        assertFalse(media.claim("n", "r2"))
        media.asked("n", "r3")
        assertTrue(media.claim("n", "r3"))
        media.answered("n", "r3", ok = true)
        media.ended("n", "r3")
        assertFalse(media.mayLeave("n", "r3"))

        // The usual order: the file is through before the answer, and the watch closes the channel.
        media.asked("n", "r4")
        assertTrue(media.claim("n", "r4"))
        assertTrue(media.started("n", "r4") { closed++ })
        media.ended("n", "r4")
        media.answered("n", "r4", ok = true)
        assertFalse(media.mayLeave("n", "r4"))
        assertEquals(1, closed)
    }

    @Test
    fun onlyAClearYesIsOk() {
        assertTrue(WearRequest.isOk("""{"v":1,"id":"a","ok":true,"result":{}}"""))
        for (bad in listOf(WearRequest.error("a", "disabled"), "", "[]", "{}")) assertFalse(bad, WearRequest.isOk(bad))
    }

    // Voice files

    private fun arrive(inbox: WearVoiceInbox, text: String) = inbox.target(action).apply { parentFile!!.mkdirs(); writeText(text) }

    @Test
    fun fileFirst() {
        val inbox = WearVoiceInbox(directory)
        inbox.begin(action)
        arrive(inbox, "voice")
        inbox.finish(action)
        val seen = mutableListOf<File?>()
        inbox.whenComplete(action) { seen += it }
        assertEquals("voice", seen.single()!!.readText())
    }

    @Test
    fun requestFirstAndExpiryAfterwardsDoesNothing() {
        val inbox = WearVoiceInbox(directory)
        val seen = mutableListOf<File?>()
        val use = { file: File? -> seen += file }
        inbox.whenComplete(action, use)
        assertTrue(seen.isEmpty())
        inbox.begin(action)
        arrive(inbox, "voice")
        inbox.finish(action)
        inbox.expire(action, use)
        assertEquals(1, seen.size)
        assertTrue(seen.single()!!.isFile)
    }

    @Test
    fun aFailedOrMissingTransferGivesNothing() {
        val inbox = WearVoiceInbox(directory)
        val seen = mutableListOf<File?>()
        val use = { file: File? -> seen += file }
        inbox.whenComplete(action, use)
        inbox.begin(action)
        inbox.finish(action)
        inbox.whenComplete(action, use)
        inbox.expire(action, use)
        assertEquals(listOf(null, null), seen)
        assertThrows(IllegalArgumentException::class.java) { inbox.target("../x") }
    }

    @Test
    fun aSecondTransferStillRunningDecides() {
        val inbox = WearVoiceInbox(directory)
        val seen = mutableListOf<File?>()
        inbox.begin(action)
        inbox.begin(action)
        inbox.whenComplete(action) { seen += it }
        inbox.finish(action)
        assertTrue(seen.isEmpty())
        arrive(inbox, "voice")
        inbox.finish(action)
        assertEquals(1, seen.size)
    }

    @Test
    fun sweepsOnlyOldFiles() {
        var now = System.currentTimeMillis()
        val inbox = WearVoiceInbox(directory) { now }
        val file = arrive(inbox, "voice")
        inbox.sweep()
        assertTrue(file.exists())
        now += WearVoiceInbox.KEEP_MS + 5_000
        inbox.sweep()
        assertFalse(file.exists())
    }

    @Test
    fun aCutOffTransferLeavesNoFile() {
        val source = File(directory, "source").apply { writeBytes(ByteArray(9_000) { it.toByte() }) }
        val wire = ByteArrayOutputStream().also { WearChannelFile.write(source, it) }.toByteArray()
        val target = File(directory, "in/$action")
        assertThrows(IOException::class.java) { WearChannelFile.read(ByteArrayInputStream(wire, 0, 5_000), target) }
        assertEquals(0, File(directory, "in").list()!!.size)
        WearChannelFile.read(ByteArrayInputStream(wire), target)
        assertEquals(9_000, target.length())
    }

    // Open work

    @Test
    fun onlyTheFirstAndTheLastPieceOfWorkChangeAnything() {
        val hold = WearHold()
        val seen = mutableListOf<Boolean>()
        hold.onChange = { seen += hold.isBusy }
        val first = hold.begin()
        val second = hold.begin()
        hold.end(first)
        hold.end(first)
        assertEquals(listOf(true), seen)
        hold.end(second)
        hold.end(second)
        assertEquals(listOf(true, false), seen)
        hold.end(hold.begin())
        assertEquals(listOf(true, false, true, false), seen)
    }

    // Requests before Dart is ready

    @Test
    fun heldRequestsGoOutInOrderOrExpire() {
        val sent = mutableListOf<String>()
        val timers = mutableListOf<() -> Unit>()
        val queue = WearRequestQueue(send = { _, json, _ -> sent += json }, later = { _, action -> timers += action })
        val answers = mutableListOf<String?>()
        fun request(id: String) = """{"id":"$id","method":"inbox"}"""
        queue.add("n", request("a")) { answers += it }
        queue.add("n", request("b")) { answers += it }
        queue.add("n", request("c")) { answers += it }
        timers[0]()
        assertEquals("not_ready", JSONObject(answers.single()!!).getString("error"))
        assertEquals("a", JSONObject(answers.single()!!).getString("id"))
        queue.ready()
        assertEquals(listOf(request("b"), request("c")), sent)
        timers.forEach { it() }
        assertEquals(1, answers.size)
        queue.add("n", request("d")) { answers += it }
        assertEquals(3, sent.size)
        queue.close()
        queue.add("n", request("e")) { answers += it }
        queue.close()
        assertEquals("e", JSONObject(answers.last()!!).getString("id"))
    }

    @Test
    fun picksASampleSizeThatKeepsEnoughPixels() {
        assertEquals(1, WearImage.sampleSize(480, 300, 480))
        assertEquals(1, WearImage.sampleSize(900, 300, 480))
        assertEquals(8, WearImage.sampleSize(4000, 3000, 480))
    }
}
