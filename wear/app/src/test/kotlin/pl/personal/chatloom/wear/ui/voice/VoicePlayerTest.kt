// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.VoiceAudio

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class VoicePlayerTest {
    private class Engine : PlayerEngine {
        val calls = mutableListOf<String>()
        var preparing: CompletableDeferred<Unit>? = null
        override fun hasOutput() = true
        override suspend fun prepare(audio: VoiceAudio, onEnd: () -> Unit, onInterrupted: () -> Unit): Long {
            calls += "prepare"
            // Like the real one: it cannot be interrupted, only released.
            preparing?.let { withContext(NonCancellable) { it.await() } }
            return 1_000
        }
        override fun start() = true.also { calls += "start" }
        override fun pause() { calls += "pause" }
        override fun release() { calls += "release" }
        override val positionMs = 0L
    }

    private val engine = Engine()
    private val errors = mutableListOf<String>()
    private val sound: Outcome<VoiceAudio> = Outcome.Ok(VoiceAudio.InMemory(byteArrayOf(1, 2, 3)))

    private fun TestScope.player() = VoicePlayer(engine, backgroundScope, { errors += it }, { it.wire })

    @Test
    fun aLateFileDoesNotStartPlaying() = runTest {
        val player = player()
        val file = CompletableDeferred<Outcome<VoiceAudio>>()
        player.toggle("a") { withContext(NonCancellable) { file.await() } }
        runCurrent()
        player.stop()
        file.complete(sound)
        runCurrent()
        assertEquals(PlayPhase.Idle, player.state.value.phase)
        assertEquals(listOf("release"), engine.calls)
        player.stop()
        assertEquals(listOf("release"), engine.calls)
    }

    @Test
    fun stoppingDuringThePreparationNeitherPlaysNorDisturbsTheNextOne() = runTest {
        val player = player()
        val first = CompletableDeferred<Unit>()
        engine.preparing = first
        player.toggle("a") { sound }
        runCurrent()
        engine.preparing = null
        player.toggle("b") { sound }
        runCurrent()
        assertEquals("b" to PlayPhase.Playing, player.state.value.id to player.state.value.phase)
        // The released player reports it as an error.
        first.completeExceptionally(IllegalStateException())
        runCurrent()
        assertEquals("b" to PlayPhase.Playing, player.state.value.id to player.state.value.phase)
        assertEquals(1, engine.calls.count { it == "start" })
        assertTrue(errors.isEmpty())
        player.stop()
        assertEquals("release", engine.calls.last())
    }

    @Test
    fun readsSoundFromMemory() {
        val source = BytesSource(byteArrayOf(1, 2, 3, 4, 5))
        assertEquals(5L, source.getSize())
        val buffer = ByteArray(4)
        assertEquals(3, source.readAt(2, buffer, 1, 3))
        assertArrayEquals(byteArrayOf(0, 3, 4, 5), buffer)
        assertEquals(1, source.readAt(4, buffer, 0, 4))
        assertEquals(-1, source.readAt(5, buffer, 0, 4))
        source.close()
        assertEquals(-1, source.readAt(0, buffer, 0, 4))
    }
}
