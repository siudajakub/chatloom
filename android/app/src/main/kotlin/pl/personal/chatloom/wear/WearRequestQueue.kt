// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

/**
 * Requests on their way to Dart, held back until it says `ready`: an engine
 * started for this request needs seconds before its handler exists. Main
 * thread only.
 */
internal class WearRequestQueue(
    private val send: (nodeId: String, json: String, answer: (String?) -> Unit) -> Unit,
    private val later: (delayMs: Long, action: () -> Unit) -> Unit,
) {
    private class Held(val nodeId: String, val json: String, val answer: (String?) -> Unit)

    private val held = ArrayList<Held>()
    private var ready = false

    fun add(nodeId: String, json: String, answer: (String?) -> Unit) {
        if (ready) return send(nodeId, json, answer)
        val request = Held(nodeId, json, answer)
        held.add(request)
        later(LIMIT_MS) { if (held.remove(request)) answer(notReady(json)) }
    }

    fun ready() {
        ready = true
        val waiting = held.toList()
        held.clear()
        waiting.forEach { send(it.nodeId, it.json, it.answer) }
    }

    fun close() {
        ready = false
        val waiting = held.toList()
        held.clear()
        waiting.forEach { it.answer(notReady(it.json)) }
    }

    private fun notReady(json: String) = WearRequest.error(WearRequest.parse(json)?.id.orEmpty(), "not_ready")

    companion object { const val LIMIT_MS = 25_000L }
}
