// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import com.google.android.gms.tasks.Tasks
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.PutDataMapRequest
import com.google.android.gms.wearable.Wearable
import com.google.android.gms.wearable.WearableListenerService
import java.io.File
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import pl.personal.chatloom.FcmPushService

/**
 * The phone's end of the Data Layer, one per process. It outlives the listener
 * service: an answer that comes after the service has gone is still sent.
 */
internal class WearBridge private constructor(private val context: Context) {
    val hold = WearHold()
    private val main = Handler(Looper.getMainLooper())
    private val voice = WearVoiceInbox(File(context.cacheDir, "wear_voice"))
    private val media = WearMediaRequests()

    /** Transfers can take a minute each; images only milliseconds. Neither may wait for the other. */
    private val transfers: ExecutorService = Executors.newFixedThreadPool(3)
    private val images: ExecutorService = Executors.newFixedThreadPool(2)
    private val control: ExecutorService = Executors.newSingleThreadExecutor()
    private val watchdog = Executors.newSingleThreadScheduledExecutor()

    private val messages by lazy { Wearable.getMessageClient(context) }
    private val channels by lazy { Wearable.getChannelClient(context) }
    private val capabilities by lazy { Wearable.getCapabilityClient(context) }
    private val dataItems by lazy { Wearable.getDataClient(context) }

    /** The Data Layer wakes the phone but does not keep it awake until Dart is done. */
    private val wakeLock by lazy {
        context.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "chatloom:wear")
            .apply { setReferenceCounted(false) }
    }

    init {
        hold.onChange = ::onWorkChanged
        control.execute(voice::sweep)
    }

    private val askForJob = Runnable { if (hold.isBusy) WearKeepAliveJob.start(context) }

    /**
     * WearableListenerService binds to itself while one of its callbacks runs,
     * and goes when the last one returns. This is the same binding for as long
     * as our answers take, without a thread that has to wait for them.
     */
    private val stay = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, service: IBinder) = Unit
        override fun onServiceDisconnected(name: ComponentName) = Unit
    }
    private var staying = false

    @Synchronized
    private fun onWorkChanged() {
        // Read again: two changes may report out of order.
        val busy = hold.isBusy
        stayBound(busy)
        if (busy) {
            // begin() ends every piece of work after this time at the latest,
            // but later work can follow without a pause.
            wakeLock.acquire(WAKE_LIMIT_MS)
            if (!jobAsked) {
                jobAsked = true
                main.postDelayed(askForJob, JOB_AFTER_MS)
            }
        } else {
            if (wakeLock.isHeld) wakeLock.release()
            jobAsked = false
            main.removeCallbacks(askForJob)
            WearKeepAliveJob.finish()
        }
    }

    private var jobAsked = false

    private fun stayBound(busy: Boolean) {
        if (busy == staying) return
        staying = busy
        try {
            if (busy) {
                val service = Intent(context, PhoneWearListenerService::class.java)
                    .setAction(WearableListenerService.BIND_LISTENER_INTENT_ACTION)
                context.bindService(service, stay, Context.BIND_AUTO_CREATE)
            } else {
                context.unbindService(stay)
            }
        } catch (e: RuntimeException) {
            log("Service binding failed: ${e.javaClass.simpleName}")
        }
    }

    /** On the listener thread; returns without waiting for the answer. */
    fun onRequest(event: MessageEvent) {
        val node = event.sourceNodeId
        val request = WearFrame.unwrap(event.data)?.let(WearRequest::parse) ?: return
        val started = SystemClock.elapsedRealtime()
        val work = begin()
        if (request.isMedia) {
            media.asked(node, request.id)
            // Dart may never answer, for example when its engine ends.
            main.postDelayed({ media.answered(node, request.id, ok = false) }, WORK_LIMIT_MS)
        }
        val answer = { json: String? ->
            // The watch must hear something, or it waits for its whole timeout.
            val text = json ?: WearRequest.error(request.id, "internal")
            if (request.isMedia) media.answered(node, request.id, ok = WearRequest.isOk(text))
            val body = WearFrame.wrap(text) ?: WearFrame.wrap(WearRequest.error(request.id, "too_large"))!!
            log("${request.method} ${body.size} B, ${SystemClock.elapsedRealtime() - started} ms")
            messages.sendMessage(node, WearPaths.RESPONSE, body).addOnCompleteListener { hold.end(work) }
            Unit
        }
        if (!request.isVoice) return toDart(node, request.json(), answer)

        val actionId = request.actionId
        if (!WearPaths.isToken(actionId)) return answer(WearRequest.error(request.id, "bad_request"))
        val use = { file: File? ->
            // Nothing has been sent: "not ready" tells the watch that a retry is safe.
            if (file == null) answer(WearRequest.error(request.id, "not_ready"))
            else toDart(node, request.json(file.path), answer)
        }
        voice.whenComplete(actionId!!, use)
        main.postDelayed({ voice.expire(actionId, use) }, VOICE_WAIT_MS)
    }

    private fun toDart(node: String, json: String, answer: (String?) -> Unit) {
        main.post {
            try {
                // The one engine that push and the activity use as well.
                val engine = FcmPushService.provideEngine(context)
                val plugin = engine.plugins.get(WearBridgePlugin::class.java) as? WearBridgePlugin
                if (plugin == null) answer(null) else plugin.request(node, json, answer)
            } catch (e: RuntimeException) {
                log("Engine failed: ${e.javaClass.simpleName}")
                answer(null)
            }
        }
    }

    /** On the listener thread. Only a voice message with a valid id is ever read. */
    fun onChannel(channel: ChannelClient.Channel) {
        val actionId = WearPaths.voiceActionId(channel.path)
        if (actionId == null) {
            channels.close(channel)
            return
        }
        // Before anything is read, so that a request arriving next knows that its file is coming.
        voice.begin(actionId)
        val work = begin()
        transfers.execute {
            val limit = closeAfter(channel)
            try {
                val input = Tasks.await(channels.getInputStream(channel), GMS_WAIT_S, TimeUnit.SECONDS)
                input.use { WearChannelFile.read(it, voice.target(actionId)) }
            } catch (e: Exception) {
                log("Voice transfer failed: ${e.javaClass.simpleName}")
            } finally {
                limit.cancel(false)
                channels.close(channel)
                voice.finish(actionId)
                hold.end(work)
            }
        }
    }

    /** [done] gets null, or the reason why the watch cannot have the file. */
    fun sendFile(nodeId: String, requestId: String, path: String, done: (String?) -> Unit) {
        val file = File(path)
        if (!WearPaths.isToken(requestId) || !isOurs(file)) return done("bad_request")
        if (!isEnabled() || !media.claim(nodeId, requestId)) return done("refused")
        val work = begin()
        transfers.execute {
            var channel: ChannelClient.Channel? = null
            val failure = try {
                // Again, because the file may have waited for a free thread.
                if (!mayLeave(nodeId, requestId)) throw IOException("Refused")
                val opened = Tasks.await(channels.openChannel(nodeId, WearPaths.MEDIA + requestId), GMS_WAIT_S, TimeUnit.SECONDS)
                channel = opened
                if (!media.started(nodeId, requestId) { channels.close(opened) } || !isEnabled()) throw IOException("Refused")
                val limit = closeAfter(opened)
                val output = Tasks.await(channels.getOutputStream(opened), GMS_WAIT_S, TimeUnit.SECONDS)
                output.use { WearChannelFile.write(file, it) }
                limit.cancel(false)
                null
            } catch (e: Exception) {
                log("File transfer failed: ${e.javaClass.simpleName}")
                "transfer_failed"
            }
            // After success the watch closes it: here that could cut off the last bytes.
            channel?.let { if (failure != null) channels.close(it) else closeAfter(it) }
            media.ended(nodeId, requestId)
            hold.end(work)
            main.post { done(failure) }
        }
    }

    /** What was allowed a moment ago no longer is; see `revokeMedia` in wear/PROTOCOL.md. */
    fun revokeMedia() = media.refuseAll()

    private fun mayLeave(nodeId: String, requestId: String) = isEnabled() && media.mayLeave(nodeId, requestId)

    /**
     * Settings > Watch, read where Dart's shared_preferences keep it
     * (`AppSettings.personalWatchEnabled`, on by default): the switch counts
     * from the moment it is moved, whatever Dart is still working on.
     */
    private fun isEnabled(): Boolean = try {
        context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getBoolean("flutter.pl.personal.watch.enabled", true)
    } catch (_: ClassCastException) {
        false
    }

    /** Only files this app made: Dart passes the path, but a mistake must not send a database away. */
    private fun isOurs(file: File): Boolean = try {
        file.isFile && file.canonicalPath.startsWith(context.cacheDir.canonicalPath + File.separator)
    } catch (_: IOException) {
        false
    }

    /** A blocked read or write ends only when its channel closes. */
    private fun closeAfter(channel: ChannelClient.Channel) =
        watchdog.schedule({ channels.close(channel) }, TRANSFER_LIMIT_S, TimeUnit.SECONDS)

    fun sendEvent(nodeIds: List<String>, json: String, done: (String?) -> Unit) {
        val body = WearFrame.wrap(json) ?: return done("too_large")
        // An event is only a hint; the watch asks again by itself when it misses one.
        nodeIds.forEach { messages.sendMessage(it, WearPaths.EVENT, body) }
        done(null)
    }

    fun publishInbox(json: String, urgent: Boolean, done: (String?) -> Unit) {
        // Switching off publishes an empty list: also the moment to stop what is still leaving.
        if (!isEnabled()) media.refuseAll()
        val body = WearFrame.wrap(json) ?: return done("too_large")
        val item = PutDataMapRequest.create(WearPaths.INBOX).apply { dataMap.putByteArray(WearPaths.INBOX_KEY, body) }
        // Urgent wakes the watch at once; otherwise Play services may collect
        // changes for up to half an hour. Hiding content must never wait.
        val request = item.asPutDataRequest().apply { if (urgent) setUrgent() }
        dataItems.putDataItem(request)
            .addOnCompleteListener { done(if (it.isSuccessful) null else "unavailable") }
    }

    fun nodes(done: (List<Map<String, Any>>?) -> Unit) = control.execute {
        val found = try {
            fun withApp(filter: Int) = Tasks.await(
                capabilities.getCapability(WearPaths.WATCH_CAPABILITY, filter), GMS_WAIT_S, TimeUnit.SECONDS,
            ).nodes
            val nearby = withApp(CapabilityClient.FILTER_REACHABLE).filter { it.isNearby }.map { it.id }.toSet()
            withApp(CapabilityClient.FILTER_ALL).map { mapOf("id" to it.id, "name" to it.displayName, "nearby" to (it.id in nearby)) }
        } catch (e: Exception) {
            log("Nodes unavailable: ${e.javaClass.simpleName}")
            null
        }
        main.post { done(found) }
    }

    fun shrinkImage(bytes: ByteArray, maxPx: Int, maxBytes: Int, done: (ByteArray?) -> Unit) = images.execute {
        val small = try {
            WearImage.shrink(bytes, maxPx, maxBytes)
        } catch (e: RuntimeException) {
            null
        } catch (e: OutOfMemoryError) {
            null
        }
        main.post { done(small) }
    }

    /** Work that never reports back must not hold the phone awake. */
    private fun begin(): Any = hold.begin().also { work ->
        main.postDelayed({ hold.end(work) }, WORK_LIMIT_MS)
    }

    private fun log(text: String) {
        if (Log.isLoggable(TAG, Log.DEBUG)) Log.d(TAG, text)
    }

    companion object {
        private const val TAG = "ChatLoomWear"
        private const val GMS_WAIT_S = 15L
        private const val TRANSFER_LIMIT_S = 60L
        private const val VOICE_WAIT_MS = 25_000L
        private const val JOB_AFTER_MS = 3_000L

        /** The longest answer the watch waits for (a transcription) and a little more. */
        private const val WORK_LIMIT_MS = 130_000L

        /** Only against a leak: the lock is released when the last piece of work ends. */
        private const val WAKE_LIMIT_MS = 10 * 60_000L

        @Volatile
        private var instance: WearBridge? = null

        fun get(context: Context): WearBridge = instance ?: synchronized(this) {
            instance ?: WearBridge(context.applicationContext).also { instance = it }
        }
    }
}
