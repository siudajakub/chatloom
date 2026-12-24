// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import com.google.android.gms.wearable.CapabilityInfo
import com.google.android.gms.wearable.WearableListenerService
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Sends what has been waiting when the phone comes back, also with the app
 * closed. Apart from [WatchListenerService], because it is switched on only
 * while something waits. The callback stays until that has been answered; the
 * answers themselves arrive on the thread of the other service.
 */
class PhoneBackService : WearableListenerService() {
    override fun onCapabilityChanged(info: CapabilityInfo) {
        if (info.nodes.isEmpty()) return
        val repository = WatchGraph.forPhoneEvents(this) ?: return
        runBlocking { withTimeoutOrNull(MAX_MS) { repository.onPhoneBack() } }
    }

    companion object {
        /** A phone app that has to start first, and a recording. */
        private const val MAX_MS = 60_000L

        internal fun listen(context: Context, on: Boolean) {
            val component = ComponentName(context, PhoneBackService::class.java)
            val wanted = if (on) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            try {
                val packages = context.packageManager
                if (packages.getComponentEnabledSetting(component) != wanted) {
                    packages.setComponentEnabledSetting(component, wanted, PackageManager.DONT_KILL_APP)
                }
            } catch (e: RuntimeException) {
                // Then the message goes out with the next sign of the phone, or when the app is opened.
                Log.w("ChatLoomWear", "Waiting for the phone failed: ${e.javaClass.simpleName}")
            }
        }
    }
}
