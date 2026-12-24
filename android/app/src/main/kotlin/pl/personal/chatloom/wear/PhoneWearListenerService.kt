// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.WearableListenerService

/**
 * Requests and voice files from the watch. Often this starts the process, with
 * no activity and no sync. The base class lets only Play services in, and Play
 * services only connect apps with our id and certificate.
 *
 * Both callbacks return at once, so that the next event is never kept waiting;
 * [WearBridge] holds the service until everything has been answered.
 */
class PhoneWearListenerService : WearableListenerService() {
    override fun onMessageReceived(event: MessageEvent) {
        if (event.path == WearPaths.REQUEST) WearBridge.get(this).onRequest(event)
    }

    override fun onChannelOpened(channel: ChannelClient.Channel) = WearBridge.get(this).onChannel(channel)
}
