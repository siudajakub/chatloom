// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.wear.remote.interactions.RemoteActivityHelper
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.ChannelClient
import com.google.android.gms.wearable.Node
import com.google.android.gms.wearable.Wearable
import com.google.android.gms.wearable.WearableStatusCodes
import java.io.File
import java.io.InputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.isActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal class GmsPhoneTransport(private val context: Context) : PhoneTransport {
    private val capabilities by lazy { Wearable.getCapabilityClient(context) }
    private val nodes by lazy { Wearable.getNodeClient(context) }
    private val messages by lazy { Wearable.getMessageClient(context) }
    private val channels by lazy { Wearable.getChannelClient(context) }

    override val secure: Boolean
        get() = context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true

    override suspend fun findPhone(): Phone = quietly {
        withTimeoutOrNull(PLAY_SERVICES_MS) {
            val reachable = capability(CapabilityClient.FILTER_REACHABLE)
            if (reachable.isNotEmpty()) return@withTimeoutOrNull choosePhone(reachable, true, emptyList())
            choosePhone(
                withApp = emptyList(),
                known = capability(CapabilityClient.FILTER_ALL).isNotEmpty(),
                connected = nodes.connectedNodes.await().map { it.short() },
            )
        }
    } ?: Phone.Unreachable

    private suspend fun capability(filter: Int) =
        capabilities.getCapability(Paths.PHONE_CAPABILITY, filter).await().nodes.map { it.short() }

    private fun Node.short() = PhoneNode(id, isNearby)

    override suspend fun send(nodeId: String, path: String, body: ByteArray): Boolean = quietly {
        // Not bounded by a timeout: giving up here would report a message as
        // unsent that Play services may still deliver. The caller bounds the whole exchange.
        try {
            messages.sendMessage(nodeId, path, body).await()
            true
        } catch (e: ApiException) {
            e.statusCode !in NOT_SENT
        }
        // Any other failure leaves it open: the answer, or its absence, decides.
    } ?: true

    override suspend fun sendFile(nodeId: String, path: String, file: File): Boolean {
        val channel = quietly { channels.openChannel(nodeId, path).await() } ?: return false
        val sent = quietly {
            val output = channels.getOutputStream(channel).await()
            blocking(channel) { output.use { ChannelFile.write(file, it) } }
            true
        } ?: false
        // On success the phone closes the channel after the last byte: closing
        // it here could cut off data that is still on its way.
        if (!sent) close(channel)
        return sent
    }

    /** Null when the channel broke before [read] had everything. */
    suspend fun <T : Any> receiveFile(channel: ChannelClient.Channel, read: (InputStream) -> T): T? {
        val received = quietly {
            val input = channels.getInputStream(channel).await()
            blocking(channel) { input.use(read) }
        }
        close(channel)
        return received
    }

    /** A blocked pipe ignores thread interrupts; only closing the channel frees it. */
    private suspend fun <T> blocking(channel: ChannelClient.Channel, block: () -> T): T =
        suspendCancellableCoroutine { waiter ->
            waiter.invokeOnCancellation { close(channel) }
            Dispatchers.IO.asExecutor().execute { waiter.resumeWith(runCatching(block)) }
        }

    fun refuse(channel: ChannelClient.Channel) = close(channel)

    private fun close(channel: ChannelClient.Channel) {
        channels.close(channel).addOnFailureListener { }
    }

    override fun phoneChanges(): Flow<Unit> = callbackFlow {
        val listener = CapabilityClient.OnCapabilityChangedListener { trySend(Unit) }
        capabilities.addListener(listener, Paths.PHONE_CAPABILITY)
        awaitClose { capabilities.removeListener(listener, Paths.PHONE_CAPABILITY) }
    }

    override suspend fun openLink(nodeId: String, link: String): Boolean = quietly {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(link))
            .addCategory(Intent.CATEGORY_BROWSABLE)
            .setPackage(context.packageName)
        withContext(Dispatchers.IO) {
            withTimeoutOrNull(OPEN_MS) {
                RemoteActivityHelper(context).startRemoteActivity(intent, nodeId).await()
                true
            }
        }
    } ?: false

    /** Play services report every problem as an exception; none of them may carry on into the UI. */
    private suspend fun <T> quietly(block: suspend () -> T): T? = try {
        block()
    } catch (e: CancellationException) {
        // A cancelled Task looks the same as our own cancellation: only pass on the latter.
        if (!currentCoroutineContext().isActive) throw e
        null
    } catch (_: Exception) {
        null
    }

    private companion object {
        const val PLAY_SERVICES_MS = 5_000L
        const val OPEN_MS = 10_000L
        val NOT_SENT = setOf(
            WearableStatusCodes.TARGET_NODE_NOT_CONNECTED,
            WearableStatusCodes.INVALID_TARGET_NODE,
            CommonStatusCodes.API_NOT_CONNECTED,
        )
    }
}
