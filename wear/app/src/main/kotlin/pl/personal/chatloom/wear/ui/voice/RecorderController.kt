// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Recording

enum class VoiceFormat(val extension: String) {
    Opus("ogg"), Aac("m4a");

    companion object {
        /** From `Chat.voice`; null when the chat takes no voice notes. */
        fun of(wire: String): VoiceFormat? = when (wire) {
            "opus" -> Opus
            "aac" -> Aac
            else -> null
        }
    }
}

/** The microphone, so the state machine can be tested without one. */
interface RecorderEngine {
    /** Starts writing [file]. Throws when the microphone cannot be opened. */
    fun start(file: File, format: VoiceFormat, onInterrupted: () -> Unit)

    /** Loudest sample since the last call, 0–1. */
    fun level(): Float

    /** True only when the file is finished and playable. */
    fun stop(): Boolean
}

sealed interface RecorderState {
    data class Ready(val tooShort: Boolean = false) : RecorderState
    data class Recording(val elapsedMs: Long, val level: Float) : RecorderState
    data class Recorded(val recording: pl.personal.chatloom.wear.data.Recording) : RecorderState
    data object Failed : RecorderState
    data object HandedOver : RecorderState
}

/** Ready → Recording → Recorded → HandedOver. Every way out of Recording closes the file first. */
class RecorderController(
    private val engine: RecorderEngine,
    private val scope: CoroutineScope,
    /** Asked for at the start of each recording. */
    private val format: () -> VoiceFormat,
    private val newFile: (extension: String) -> File,
    private val now: () -> Long,
) {
    private val _state = MutableStateFlow<RecorderState>(RecorderState.Ready())
    val state: StateFlow<RecorderState> = _state.asStateFlow()

    private var file: File? = null
    private var startedAt = 0L
    private var meter: Job? = null
    private val peaks = ArrayList<Int>()

    /** The main button: starts, or stops what is running. */
    fun toggle() {
        when (_state.value) {
            is RecorderState.Ready, RecorderState.Failed -> start()
            is RecorderState.Recording -> stop()
            is RecorderState.Recorded, RecorderState.HandedOver -> Unit
        }
    }

    private fun start() {
        val chosen = format()
        val target = newFile(chosen.extension)
        file = target
        peaks.clear()
        try {
            engine.start(target, chosen, onInterrupted = ::interrupt)
        } catch (_: Exception) {
            dropFile()
            _state.value = RecorderState.Failed
            return
        }
        startedAt = now()
        _state.value = RecorderState.Recording(0, 0f)
        meter = scope.launch {
            while (isActive) {
                delay(MeterMs)
                val level = engine.level().coerceIn(0f, 1f)
                peaks += (level * 1024).toInt()
                val elapsed = now() - startedAt
                if (elapsed >= MaxMs) {
                    stop()
                    return@launch
                }
                _state.value = RecorderState.Recording(elapsed, level)
            }
        }
    }

    private fun stop() {
        if (_state.value !is RecorderState.Recording) return
        val elapsed = (now() - startedAt).coerceAtMost(MaxMs)
        // Set first: engine.stop() may report an interruption on its way out.
        _state.value = RecorderState.Ready()
        val finished = try {
            engine.stop()
        } catch (_: Exception) {
            false
        }
        val target = file
        _state.value = when {
            elapsed < MinMs -> RecorderState.Ready(tooShort = true)
            !finished || target == null || target.length() == 0L -> RecorderState.Failed
            else -> RecorderState.Recorded(Recording(target, elapsed, waveform(peaks)))
        }
        if (_state.value !is RecorderState.Recorded) dropFile()
        meter?.cancel()
        meter = null
    }

    /** Leaving the screen, ambient mode or a call: keep what was said, record nothing more. */
    fun interrupt() = stop()

    fun discard() {
        if (_state.value !is RecorderState.Recorded) return
        dropFile()
        _state.value = RecorderState.Ready()
    }

    /** Gives the finished file away once; a second tap gets null. */
    fun handOver(): Recording? {
        val recorded = _state.value as? RecorderState.Recorded ?: return null
        file = null
        _state.value = RecorderState.HandedOver
        return recorded.recording
    }

    fun restore(recording: Recording) {
        if (!recording.file.exists()) return
        file = recording.file
        _state.value = RecorderState.Recorded(recording)
    }

    /** The screen is gone for good: nothing unsent stays on disk. */
    fun close() {
        stop()
        discard()
    }

    private fun dropFile() {
        file?.delete()
        file = null
    }

    companion object {
        const val MaxMs = 5 * 60_000L
        const val MinMs = 700L
        const val MeterMs = 50L
        const val WaveformPeaks = 100

        /** At most [WaveformPeaks] values, each the loudest of its slice. */
        fun waveform(peaks: List<Int>): List<Int> {
            if (peaks.size <= WaveformPeaks) return peaks.map { it.coerceIn(0, 1024) }
            return List(WaveformPeaks) { i ->
                val from = i * peaks.size / WaveformPeaks
                val to = (i + 1) * peaks.size / WaveformPeaks
                peaks.subList(from, to).max().coerceIn(0, 1024)
            }
        }
    }
}
