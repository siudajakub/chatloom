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
        var level: Int? = 3
        override fun volume() = level?.let { Volume(it, 4) }
        override fun turnVolume(louder: Boolean) { level = (level!! + if (louder) 1 else -1).coerceIn(0, 4) }
        var takesSpeed = true
        override fun setSpeed(speed: Float) = takesSpeed.also { calls += "speed $speed" }
        override var chosenSpeed: Float? = null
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
    fun theVolumeCanBeTurnedOnlyWhileItPlays() = runTest {
        val player = player()
        player.turnVolume(louder = true)
        assertEquals(3, engine.level)
        player.toggle("a") { sound }
        runCurrent()
        repeat(2) { player.turnVolume(louder = true) }
        assertEquals(Volume(4, 4), player.volume.value)
        player.pause()
        assertEquals(null, player.volume.value)
        // Turned elsewhere in the meantime.
        engine.level = 1
        player.toggle("a") { sound }
        runCurrent()
        assertEquals(Volume(1, 4), player.volume.value)
        player.stop()
        assertEquals(null, player.volume.value)
    }

    @Test
    fun anOutputWithItsOwnVolumeHasNoneToTurn() = runTest {
        engine.level = null
        val player = player()
        player.toggle("a") { sound }
        runCurrent()
        player.turnVolume(louder = true)
        assertEquals(PlayPhase.Playing, player.state.value.phase)
        assertEquals(null, player.volume.value)
    }

    @Test
    fun aNoteStartsAtTheUsualSpeedAndTheNextOneIsRemembered() = runTest {
        val player = player()
        player.toggle("a") { sound }
        runCurrent()
        assertEquals(1.25f, player.state.value.speed)
        assertEquals(null, engine.chosenSpeed)
        val heard = (1..4).map { player.nextSpeed(); player.state.value.speed }
        assertEquals(listOf(1.5f, 1.75f, 1f, 1.25f), heard)
        repeat(3) { player.nextSpeed() }
        player.stop()
        // The user's own choice, plain speed too, is kept.
        assertEquals(1f, engine.chosenSpeed)
        player.toggle("b") { sound }
        runCurrent()
        assertEquals(1f, player.state.value.speed)
    }

    @Test
    fun aPausedNoteDoesNotGoOnByItselfWhenItsSpeedChanges() = runTest {
        val player = player()
        player.toggle("a") { sound }
        runCurrent()
        player.pause()
        engine.calls.clear()
        player.nextSpeed()
        assertEquals(PlayPhase.Paused to 1.5f, player.state.value.phase to player.state.value.speed)
        assertTrue(engine.calls.isEmpty())
        player.toggle("a") { sound }
        runCurrent()
        assertEquals(listOf("start", "speed 1.5"), engine.calls)
    }

    @Test
    fun anOwnRecordingAndAnOutputWithOneSpeedPlayPlain() = runTest {
        val player = player()
        player.toggle("draft", plain = true) { sound }
        runCurrent()
        assertEquals(1f, player.state.value.speed)
        engine.takesSpeed = false
        player.toggle("a") { sound }
        runCurrent()
        assertEquals(PlayPhase.Playing to 1f, player.state.value.phase to player.state.value.speed)
        player.nextSpeed()
        assertEquals(1f, player.state.value.speed)
        assertEquals(null, engine.chosenSpeed)
    }

    @Test
    fun whatIsLeftIsTheTimeToListen() {
        assertEquals(8_000L, Playback("a", PlayPhase.Playing, 4_000, 14_000, 1.25f).leftMs(14_000))
        assertEquals(0L, Playback("a", PlayPhase.Playing, 15_000, 14_000, 1.5f).leftMs(14_000))
        assertEquals(listOf("1×", "1.25×", "1.5×", "1.75×"), VoiceSpeed.All.map(VoiceSpeed::label))
        assertEquals(1.25f, VoiceSpeed.of(2f))
    }

    @Test
    fun everyClickOfABezelIsOneStep() {
        val dial = VolumeDial(48f)
        assertEquals(listOf(1, 1, -1), listOf(136f to 0L, 136f to 30L, -136f to 60L).map { (px, at) -> dial.turn(px, at) })
    }

    @Test
    fun aCrownAddsUpToSteps() {
        val dial = VolumeDial(48f)
        assertEquals(listOf(0, 0, 1, 0), (0L..3L).map { dial.turn(20f, it * 10) })
        // The rest of the movement before a pause, or before turning back, is forgotten.
        assertEquals(0, dial.turn(40f, 2_000))
        assertEquals(0, dial.turn(-20f, 2_010))
        assertEquals(-1, dial.turn(-30f, 2_020))
        assertTrue(dial.stillTurning(2_300))
        assertEquals(false, dial.stillTurning(3_000))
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
