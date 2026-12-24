// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaDataSource
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.VoiceAudio

/** One prepared recording at a time. */
interface PlayerEngine {
    /** False when neither a speaker nor headphones can play. */
    fun hasOutput(): Boolean
    suspend fun prepare(audio: VoiceAudio, onEnd: () -> Unit, onInterrupted: () -> Unit): Long
    fun start(): Boolean
    fun pause()
    fun release()
    val positionMs: Long

    /** Of everything the watch plays; null where the output sets its own. */
    fun volume(): Volume?
    /** One step louder or quieter. */
    fun turnVolume(louder: Boolean)

    /** Of what plays now, with the pitch unchanged. False when this output cannot. */
    fun setSpeed(speed: Float): Boolean
    /** What the user chose last, kept across restarts; null before the first choice. */
    var chosenSpeed: Float?
}

object VoiceSpeed {
    val All = listOf(1f, 1.25f, 1.5f, 1.75f)
    const val Default = 1.25f

    fun next(current: Float) = All[(All.indexOf(current) + 1) % All.size]
    fun of(chosen: Float?) = chosen?.takeIf { it in All } ?: Default
    fun label(speed: Float) = "${if (speed % 1f == 0f) speed.toInt() else speed}×"
}

data class Volume(val level: Int, val max: Int) {
    val share get() = if (max > 0) (level.toFloat() / max).coerceIn(0f, 1f) else 0f
}

enum class PlayPhase { Idle, Loading, Playing, Paused }

data class Playback(val id: String? = null, val phase: PlayPhase = PlayPhase.Idle, val positionMs: Long = 0, val durationMs: Long = 0, val speed: Float = 1f) {
    fun of(id: String): Playback = if (this.id == id) this else Playback()
    val progress get() = if (durationMs > 0) (positionMs.toFloat() / durationMs).coerceIn(0f, 1f) else 0f

    /** The time the user still has to listen, of a note as long as [total]. */
    fun leftMs(total: Long): Long = ((total - positionMs).coerceAtLeast(0) / speed).toLong()
}

/** Plays one voice note at a time, wherever its row is. */
class VoicePlayer(
    private val engine: PlayerEngine,
    private val scope: CoroutineScope,
    private val onError: (String) -> Unit,
    private val failureText: (Failure) -> String,
) {
    private val _state = MutableStateFlow(Playback())
    val state: StateFlow<Playback> = _state.asStateFlow()
    private val _volume = MutableStateFlow<Volume?>(null)

    /** Known while something plays, and only then can it be turned. */
    val volume: StateFlow<Volume?> = _volume.asStateFlow()
    private var job: Job? = null
    private val watched = MutableStateFlow(true)

    /** Sound goes on under a dimmed screen, but nobody needs its position there. */
    fun watch(value: Boolean) {
        watched.value = value
    }

    /** [plain]: at its own speed, as a recording that is checked before it goes out. */
    fun toggle(id: String, plain: Boolean = false, source: suspend () -> Outcome<VoiceAudio>) {
        val now = _state.value
        when {
            now.id != id || now.phase == PlayPhase.Idle -> load(id, plain, source)
            now.phase == PlayPhase.Playing -> pause()
            now.phase == PlayPhase.Paused -> resume()
            // Loading: a second tap cancels.
            else -> stop()
        }
    }

    private fun load(id: String, plain: Boolean, source: suspend () -> Outcome<VoiceAudio>) {
        stop()
        if (!engine.hasOutput()) {
            onError("Connect headphones to listen")
            return
        }
        _state.value = Playback(id, PlayPhase.Loading)
        job = scope.launch {
            val result = source()
            // Stopped while loading: whatever arrives now belongs to nobody, and
            // another message may already be playing.
            ensureActive()
            val audio = when (result) {
                is Outcome.Ok -> result.value
                is Outcome.Failed -> return@launch fail("Couldn't play. ${failureText(result.reason)}")
            }
            val duration = try {
                engine.prepare(audio, onEnd = ::stop, onInterrupted = ::pause)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Releasing a player in the middle of its preparation fails like a damaged file.
                ensureActive()
                return@launch fail("Couldn't play this message")
            }
            ensureActive()
            _state.value = Playback(id, PlayPhase.Paused, 0, duration, if (plain) 1f else VoiceSpeed.of(engine.chosenSpeed))
            resume()
        }
    }

    private fun resume() {
        if (!engine.start()) return fail("Something else is using the sound")
        val wanted = _state.value.speed
        _state.value = _state.value.copy(phase = PlayPhase.Playing, speed = if (engine.setSpeed(wanted)) wanted else 1f)
        _volume.value = engine.volume()
        job = scope.launch {
            watched.collectLatest { seen ->
                while (seen) {
                    delay(PollMs)
                    val now = _state.value
                    if (now.phase == PlayPhase.Playing) _state.value = now.copy(positionMs = engine.positionMs)
                }
            }
        }
    }

    fun pause() {
        if (_state.value.phase != PlayPhase.Playing) return
        engine.pause()
        job?.cancel()
        _volume.value = null
        _state.value = _state.value.copy(phase = PlayPhase.Paused, positionMs = engine.positionMs)
    }

    /** Safe at any time, also while loading. Releasing the engine drops sound held in memory. */
    fun stop() {
        job?.cancel()
        job = null
        _volume.value = null
        if (_state.value.phase != PlayPhase.Idle) engine.release()
        _state.value = Playback()
    }

    /** False when nothing changed: at the end of the scale, or while nothing plays. */
    fun turnVolume(louder: Boolean): Boolean {
        val before = _volume.value ?: return false
        engine.turnVolume(louder)
        return engine.volume().also { _volume.value = it } != before
    }

    /** The next speed, for this note and all later ones. */
    fun nextSpeed() {
        val now = _state.value
        if (now.phase != PlayPhase.Playing && now.phase != PlayPhase.Paused) return
        val next = VoiceSpeed.next(now.speed)
        // A paused player would start by itself; it takes the speed when it goes on.
        if (now.phase == PlayPhase.Playing && !engine.setSpeed(next)) return
        engine.chosenSpeed = next
        _state.value = now.copy(positionMs = engine.positionMs, speed = next)
    }

    private fun fail(text: String) {
        stop()
        onError(text)
    }

    private companion object {
        const val PollMs = 250L
    }
}

/** Sound that must not touch the disk. The player reads it on threads of its own. */
internal class BytesSource(@Volatile private var bytes: ByteArray) : MediaDataSource() {
    override fun getSize(): Long = bytes.size.toLong()

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        val all = bytes
        if (size == 0) return 0
        if (position < 0 || position >= all.size) return -1
        val from = position.toInt()
        val count = minOf(size, all.size - from)
        all.copyInto(buffer, offset, from, from + count)
        return count
    }

    override fun close() {
        bytes = ByteArray(0)
    }
}

class AndroidPlayer(private val context: Context) : PlayerEngine {
    private val audio = context.getSystemService(AudioManager::class.java)
    private val main = Handler(Looper.getMainLooper())
    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build()
    private var player: MediaPlayer? = null
    private var focus: AudioFocusRequest? = null
    private var interrupted: () -> Unit = {}
    private var unplugged: BroadcastReceiver? = null
    private val kept = context.getSharedPreferences("playback", Context.MODE_PRIVATE)

    override var chosenSpeed: Float?
        get() = if (kept.contains(SpeedKey)) kept.getFloat(SpeedKey, VoiceSpeed.Default) else null
        set(value) = kept.edit().apply { if (value == null) remove(SpeedKey) else putFloat(SpeedKey, value) }.apply()

    override fun hasOutput(): Boolean = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
        it.type in setOf(
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_BLE_HEADSET,
            AudioDeviceInfo.TYPE_BLE_SPEAKER, AudioDeviceInfo.TYPE_HEARING_AID, AudioDeviceInfo.TYPE_USB_HEADSET,
        )
    }

    override suspend fun prepare(audio: VoiceAudio, onEnd: () -> Unit, onInterrupted: () -> Unit): Long {
        release()
        interrupted = onInterrupted
        val next = MediaPlayer()
        player = next
        next.setAudioAttributes(attributes)
        next.setOnCompletionListener { onEnd() }
        next.setOnErrorListener { _, _, _ -> onEnd(); true }
        withContext(Dispatchers.IO) {
            when (audio) {
                is VoiceAudio.Stored -> next.setDataSource(audio.file.path)
                is VoiceAudio.InMemory -> next.setDataSource(BytesSource(audio.bytes))
            }
            next.prepare()
        }
        return next.duration.toLong()
    }

    override fun start(): Boolean {
        val current = player ?: return false
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            .setAudioAttributes(attributes)
            .setOnAudioFocusChangeListener({ change -> if (change < 0) interrupted() }, main)
            .build()
        if (audio.requestAudioFocus(request) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return false
        focus = request
        // Headphones taken off must not move a private message to the speaker.
        unplugged = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) = interrupted()
        }.also { context.registerReceiver(it, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)) }
        current.start()
        return true
    }

    override fun pause() {
        player?.takeIf { it.isPlaying }?.pause()
        quiet()
    }

    override fun release() {
        player?.release()
        player = null
        quiet()
    }

    override val positionMs: Long get() = player?.currentPosition?.toLong() ?: 0

    override fun volume(): Volume? =
        if (audio.isVolumeFixed) null else Volume(audio.getStreamVolume(AudioManager.STREAM_MUSIC), audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC))

    override fun turnVolume(louder: Boolean) {
        try {
            audio.adjustStreamVolume(AudioManager.STREAM_MUSIC, if (louder) AudioManager.ADJUST_RAISE else AudioManager.ADJUST_LOWER, 0)
        } catch (_: SecurityException) {
            // Do not disturb may forbid it; the level shown stays the real one.
        }
    }

    override fun setSpeed(speed: Float): Boolean {
        val current = player ?: return false
        return try {
            if (current.playbackParams.speed != speed) current.playbackParams = current.playbackParams.setSpeed(speed).setPitch(1f)
            true
        } catch (_: RuntimeException) {
            // Some outputs take no other speed; the note goes on as it was recorded.
            false
        }
    }

    private fun quiet() {
        unplugged?.let(context::unregisterReceiver)
        unplugged = null
        focus?.let(audio::abandonAudioFocusRequest)
        focus = null
    }

    private companion object {
        const val SpeedKey = "speed"
    }
}
