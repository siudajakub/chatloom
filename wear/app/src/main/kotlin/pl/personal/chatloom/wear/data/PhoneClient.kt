// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.buildJsonObject

/** Unknown fields are ignored and nulls fall back to defaults, so newer phones never break the watch. */
internal val WireJson = Json {
    ignoreUnknownKeys = true
    coerceInputValues = true
    isLenient = true
    explicitNulls = false
}

@Serializable
internal data class Request(val v: Int, val id: String, val method: String, val secure: Boolean, val params: JsonObject)

@Serializable
internal data class Response(
    val v: Int = 1,
    val id: String = "",
    val ok: Boolean = false,
    val result: JsonObject? = null,
    val error: String? = null,
)

/** Matches requests with responses. The timeout covers a phone app that has to start first. */
internal class PhoneClient(
    private val transport: PhoneTransport,
    private val onLink: (Link) -> Unit = {},
    /** The phone has taken note of this watch lock state. */
    private val onReported: (secure: Boolean) -> Unit = {},
    private val newId: () -> String = { UUID.randomUUID().toString() },
) {
    private class Waiting(val node: String?, val answer: CompletableDeferred<Response>)

    private val waiting = ConcurrentHashMap<String, Waiting>()

    /**
     * [prepare] runs once the phone is known and before the request leaves
     * (voice files); false means that nothing was sent.
     */
    suspend fun call(
        method: String,
        id: String = newId(),
        timeoutMs: Long = TIMEOUT_MS,
        prepare: suspend (nodeId: String) -> Boolean = { true },
        params: JsonObjectBuilder.() -> Unit = {},
    ): Outcome<JsonObject> {
        val request = Request(1, id, method, transport.secure, buildJsonObject(params))
        val body = Frame.wrap(WireJson.encodeToString(Request.serializer(), request))
            ?: return Outcome.Failed(Failure.TooLarge)
        val node = when (val phone = transport.findPhone()) {
            is Phone.Found -> phone.nodeId
            Phone.NoApp -> return unreachable(Link.NoPhoneApp, Failure.NoPhoneApp)
            Phone.Unreachable -> return unreachable(Link.PhoneUnreachable, Failure.PhoneUnreachable)
        }
        if (!prepare(node)) return unreachable(Link.PhoneUnreachable, Failure.PhoneUnreachable)

        val mine = Waiting(node, CompletableDeferred())
        waiting[id] = mine
        try {
            val response = withTimeoutOrNull(timeoutMs) {
                if (transport.send(node, Paths.REQUEST, body)) mine.answer.await() else NOT_SENT
            }
            return when {
                response === NOT_SENT -> unreachable(Link.PhoneUnreachable, Failure.PhoneUnreachable)
                response == null -> unreachable(Link.PhoneUnreachable, Failure.Timeout)
                else -> {
                    // A switched-off phone app does not remember anything about the watch.
                    if (response.error != Failure.Disabled.wire) onReported(request.secure)
                    outcome(response)
                }
            }
        } finally {
            waiting.remove(id, mine)
        }
    }

    /**
     * Returns the response when nobody waits for it any more (it was late, or
     * the watch app has been restarted since), so that a send can still settle.
     */
    fun onResponse(nodeId: String, body: ByteArray): Response? {
        val response = Frame.unwrap(body)?.let {
            runCatching { WireJson.decodeFromString(Response.serializer(), it) }.getOrNull()
        }?.takeIf { it.id.isNotEmpty() } ?: return null
        onLink(Link.Connected)
        val request = waiting[response.id] ?: return response
        if (request.node != nodeId) return null
        request.answer.complete(response)
        return null
    }

    fun outcome(response: Response): Outcome<JsonObject> =
        if (response.ok) Outcome.Ok(response.result ?: JsonObject(emptyMap()))
        else Outcome.Failed(Failure.of(response.error))

    private fun unreachable(link: Link, failure: Failure): Outcome.Failed {
        onLink(link)
        return Outcome.Failed(failure)
    }

    companion object {
        /** A phone app that is not running needs up to 25 s to start and 24 s to answer. */
        const val TIMEOUT_MS = 52_000L
        private val NOT_SENT = Response(id = "-")
    }
}
