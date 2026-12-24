// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.voice

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaRecorder
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.io.File

class AndroidRecorder(private val context: Context) : RecorderEngine {
    private val audio = context.getSystemService(AudioManager::class.java)
    private var recorder: MediaRecorder? = null
    private var focus: AudioFocusRequest? = null

    override fun start(file: File, format: VoiceFormat, onInterrupted: () -> Unit) {
        check(audio.mode == AudioManager.MODE_NORMAL) { "in a call" }
        // Exclusive, so nothing plays into the note; a call takes the focus away and ends it.
        val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
            .setAudioAttributes(
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build(),
            )
            .setOnAudioFocusChangeListener({ change -> if (change < 0) onInterrupted() }, Handler(Looper.getMainLooper()))
            .build()
        check(audio.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) { "no audio focus" }
        focus = request
        @Suppress("DEPRECATION")
        val next = if (Build.VERSION.SDK_INT >= 31) MediaRecorder(context) else MediaRecorder()
        try {
            next.setAudioSource(MediaRecorder.AudioSource.MIC)
            when (format) {
                VoiceFormat.Opus -> {
                    next.setOutputFormat(MediaRecorder.OutputFormat.OGG)
                    next.setAudioEncoder(MediaRecorder.AudioEncoder.OPUS)
                    next.setAudioSamplingRate(48_000)
                }
                VoiceFormat.Aac -> {
                    next.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                    next.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                    next.setAudioSamplingRate(44_100)
                }
            }
            next.setAudioChannels(1)
            next.setAudioEncodingBitRate(64_000)
            next.setOutputFile(file)
            next.setOnErrorListener { _, _, _ -> onInterrupted() }
            next.prepare()
            next.start()
        } catch (e: Exception) {
            next.release()
            dropFocus()
            throw e
        }
        recorder = next
    }

    override fun level(): Float = try {
        (recorder?.maxAmplitude ?: 0) / 32767f
    } catch (_: IllegalStateException) {
        0f
    }

    override fun stop(): Boolean {
        val current = recorder ?: return false
        recorder = null
        return try {
            current.stop()
            true
        } catch (_: RuntimeException) {
            // Documented: thrown when no valid audio was received; the file is unusable.
            false
        } finally {
            current.release()
            dropFocus()
        }
    }

    private fun dropFocus() {
        focus?.let(audio::abandonAudioFocusRequest)
        focus = null
    }
}
