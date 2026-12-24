// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.DataEvent
import com.google.android.gms.wearable.DataEventBuffer
import com.google.android.gms.wearable.DataMapItem
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.WearableListenerService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Everything the phone sends, also when no screen is open: a late answer
 * settles its message and a new inbox reaches the tile. The callbacks run on
 * the service's own thread, which keeps the service alive until they return.
 *
 * Any of them may have started the process, so each does only what somebody
 * waits for. A phone that comes and goes is not among them: that matters to an
 * open screen, which listens by itself ([PhoneTransport.phoneChanges]), and to
 * a message that waits, for which there is [PhoneBackService].
 */
class WatchListenerService : WearableListenerService() {
    override fun onMessageReceived(event: MessageEvent) {
        val repository = when (event.path) {
            // May be the late answer to a send from before this process.
            Paths.RESPONSE -> WatchGraph.forPhoneEvents(this)
            Paths.EVENT -> WatchGraph.running()
            else -> null
        } ?: return
        handle { repository.onMessage(event.sourceNodeId, event.path, event.data) }
    }

    override fun onDataChanged(events: DataEventBuffer) {
        // The buffer is closed when this method returns.
        val latest = events.lastOrNull { it.type == DataEvent.TYPE_CHANGED && it.dataItem.uri.path == Paths.INBOX }
            ?.let { DataMapItem.fromDataItem(it.dataItem).dataMap.getByteArray(Paths.INBOX_KEY) } ?: return
        val repository = WatchGraph.forPhoneEvents(this) ?: return
        handle { repository.onPublishedInbox(latest) }
    }

    override fun onChannelOpened(channel: ChannelClient.Channel) {
        if (!channel.path.startsWith(Paths.MEDIA)) return
        val repository = WatchGraph.running()
        val requestId = channel.path.removePrefix(Paths.MEDIA)
        // Off this thread: the answers of other requests arrive on it meanwhile.
        // A file is only wanted while its request waits, so the app is in use.
        CoroutineScope(Dispatchers.IO).launch {
            val transport = GmsPhoneTransport(applicationContext)
            val read = repository?.mediaReader(requestId)
            if (read == null) transport.refuse(channel)
            else repository?.onMediaReceived(requestId, transport.receiveFile(channel, read))
        }
    }

    private fun handle(block: suspend () -> Unit) {
        runBlocking { withTimeoutOrNull(MAX_MS) { block() } }
    }

    private companion object { const val MAX_MS = 10_000L }
}
