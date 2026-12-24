// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import pl.personal.chatloom.wear.ui.voice.RecorderController
import pl.personal.chatloom.wear.ui.voice.RecorderState
import pl.personal.chatloom.wear.ui.voice.VoiceFormat

@OptIn(ExperimentalCoroutinesApi::class)
class RecorderControllerTest {
    private val engine = FakeRecorder()
    private val folder = Files.createTempDirectory("voice").toFile()
    private fun TestScope.recorder() = RecorderController(engine, backgroundScope, { VoiceFormat.Opus }, { File(folder, "note.$it") }, { currentTime })
    private fun files() = folder.listFiles().orEmpty().size

    @Test fun `records, stops and hands a finished file over once`() = runTest {
        val recorder = recorder()
        recorder.toggle()
        advanceTimeBy(3_000)
        assertTrue(recorder.state.value is RecorderState.Recording)
        recorder.toggle()
        val done = (recorder.state.value as RecorderState.Recorded).recording
        assertEquals(3_000, done.durationMs)
        assertEquals("complete", done.file.readText())
        assertTrue(done.waveform.size in 1..100 && done.waveform.all { it in 0..1024 })
        assertEquals(done, recorder.handOver())
        assertNull("second tap", recorder.handOver())
        recorder.close()
        assertTrue("the file now belongs to the sender", done.file.exists())
    }

    @Test fun `stops by itself after five minutes`() = runTest {
        val recorder = recorder()
        recorder.toggle()
        advanceTimeBy(RecorderController.MaxMs + 1_000)
        val done = (recorder.state.value as RecorderState.Recorded).recording
        assertEquals(RecorderController.MaxMs, done.durationMs)
        assertEquals(100, done.waveform.size)
        assertEquals(1, engine.stops)
    }

    @Test fun `a call keeps what was said`() = runTest {
        val recorder = recorder()
        recorder.toggle()
        advanceTimeBy(2_000)
        engine.interrupt()
        engine.interrupt()
        assertTrue(recorder.state.value is RecorderState.Recorded)
        assertEquals(1, engine.stops)
    }

    @Test fun `too short, broken and refused recordings leave no file`() = runTest {
        val recorder = recorder()
        recorder.toggle()
        advanceTimeBy(300)
        recorder.toggle()
        assertEquals(RecorderState.Ready(tooShort = true), recorder.state.value)
        assertEquals(0, files())

        engine.failStop = true
        recorder.toggle()
        advanceTimeBy(2_000)
        recorder.toggle()
        assertEquals(RecorderState.Failed, recorder.state.value)
        assertEquals(0, files())

        engine.failStart = true
        recorder.toggle()
        assertEquals(RecorderState.Failed, recorder.state.value)
        assertEquals(0, files())
    }

    @Test fun `closing while recording stops the microphone and removes the file`() = runTest {
        val recorder = recorder()
        recorder.toggle()
        advanceTimeBy(2_000)
        recorder.close()
        assertEquals(1, engine.stops)
        assertEquals(0, files())
        assertFalse(recorder.state.value is RecorderState.Recording)
    }

    @Test fun `waveform keeps the peaks`() {
        val peaks = List(1_000) { if (it == 505) 1024 else 10 }
        val wave = RecorderController.waveform(peaks)
        assertEquals(100, wave.size)
        assertEquals(1024, wave[50])
        assertEquals(99, wave.count { it == 10 })
    }
}
