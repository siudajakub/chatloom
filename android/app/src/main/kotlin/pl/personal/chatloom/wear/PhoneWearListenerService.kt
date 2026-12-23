// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.os.Looper
import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.WearableListenerService

/**
 * Requests and voice files from the watch. Often this starts the process, with
 * no activity and no sync. The base class lets only Play services in, and Play
 * services only connect apps with our id and certificate.
 */
class PhoneWearListenerService : WearableListenerService() {
    @Volatile
    private var destroyed = false

    override fun onMessageReceived(event: MessageEvent) {
        if (event.path != WearPaths.REQUEST) return
        val bridge = WearBridge.get(this)
        bridge.onRequest(event)
        stayFor(bridge)
    }

    override fun onChannelOpened(channel: ChannelClient.Channel) {
        val bridge = WearBridge.get(this)
        bridge.onChannel(channel)
        stayFor(bridge)
    }

    /** See [WearHold]. Runs on the service's event thread, whose queue holds the next events. */
    private fun stayFor(bridge: WearBridge) {
        val queue = Looper.myQueue()
        bridge.hold.await(STAY_MS) { destroyed || !queue.isIdle }
    }

    override fun onDestroy() {
        // The base class now joins the event thread from the main thread, where
        // the answers arrive: without this the two would wait for each other.
        destroyed = true
        super.onDestroy()
    }

    private companion object {
        /** A voice file, a cold start and an answer in a row: 25 + 25 + 24 s. */
        const val STAY_MS = 80_000L
    }
}
