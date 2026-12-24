// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import kotlinx.coroutines.flow.Flow

internal object Paths {
    const val REQUEST = "/chatloom/v1/req"
    const val RESPONSE = "/chatloom/v1/res"
    const val EVENT = "/chatloom/v1/event"
    const val INBOX = "/chatloom/v1/inbox"
    const val INBOX_KEY = "b"
    const val VOICE = "/chatloom/v1/voice/"
    const val MEDIA = "/chatloom/v1/media/"
    const val PHONE_CAPABILITY = "chatloom_phone"
}

/** Everything the watch needs from Play services, so that the logic above it runs in plain JVM tests. */
internal interface PhoneTransport {
    /** Whether the watch itself has a PIN, pattern or password. */
    val secure: Boolean

    /** The phone to talk to right now; answers at once, never waits for a connection. */
    suspend fun findPhone(): Phone

    /** False only when the message has certainly not left the watch; it may then be sent again without asking. */
    suspend fun send(nodeId: String, path: String, body: ByteArray): Boolean

    /** False when the file did not leave the watch completely. */
    suspend fun sendFile(nodeId: String, path: String, file: File): Boolean

    /** Emits when the phone comes within reach or goes; only while collected. */
    fun phoneChanges(): Flow<Unit>

    suspend fun openLink(nodeId: String, link: String): Boolean
}

internal sealed interface Phone {
    data class Found(val nodeId: String) : Phone
    data object Unreachable : Phone
    data object NoApp : Phone
}

internal data class PhoneNode(val id: String, val nearby: Boolean)

/** Nearby first: a node reached through the cloud is slower and costs the watch's own radio. */
internal fun choosePhone(withApp: List<PhoneNode>, known: Boolean, connected: List<PhoneNode>): Phone {
    val best = withApp.sortedWith(compareByDescending<PhoneNode> { it.nearby }.thenBy { it.id }).firstOrNull()
    return when {
        best != null -> Phone.Found(best.id)
        // A phone is there and has never announced ChatLoom: it is not installed.
        !known && connected.isNotEmpty() -> Phone.NoApp
        else -> Phone.Unreachable
    }
}
