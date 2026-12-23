// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Asks the phone to report changes while a screen shows them and at no other
 * time. A subscription lasts 90 s on the phone and simply runs out.
 */
internal class LiveUpdates(
    private val scope: CoroutineScope,
    private val now: () -> Long,
    private val subscribe: suspend (chatId: String?) -> Answer,
    private val onReconnected: () -> Unit,
) {
    enum class Answer { Ok, Refused, NoAnswer }

    /** Viewers per chat; [INBOX] stands for the lists. [wake] restarts the wait after a failure. */
    private data class Viewers(val counts: Map<String, Int> = emptyMap(), val wake: Int = 0)

    private val viewers = MutableStateFlow(Viewers())

    init {
        scope.launch {
            var failed = false
            var covered = emptySet<String>()
            var coveredAt = 0L
            viewers.collectLatest { now ->
                // While a chat is open the phone reports only that chat, so going
                // back to the list needs a subscription of its own.
                val shown = now.counts.keys
                val keys = (shown - INBOX).ifEmpty { shown }
                // Leaving one of two chats needs no new subscription, only the next renewal.
                if (!failed && keys.isNotEmpty() && covered.containsAll(keys)) {
                    delay((coveredAt + RENEW_MS - now()).coerceIn(0, RENEW_MS))
                }
                while (keys.isNotEmpty()) {
                    val answers = keys.map { key -> subscribe(key.takeIf { it != INBOX }) }
                    val ok = answers.all { it == Answer.Ok }
                    if (ok) {
                        covered = keys
                        coveredAt = now()
                        if (failed) onReconnected()
                    }
                    failed = !ok
                    delay(if (Answer.NoAnswer in answers) RETRY_MS else RENEW_MS)
                }
            }
        }
    }

    fun shows(key: String) = key in viewers.value.counts

    fun chats(): Set<String> = viewers.value.counts.keys - INBOX

    fun enter(key: String) = viewers.update { it.copy(counts = it.counts + (key to (it.counts[key] ?: 0) + 1)) }

    /** Lingers, so that a rotation or a step into a message and back does not resubscribe. */
    fun leave(key: String) {
        scope.launch {
            delay(LINGER_MS)
            viewers.update {
                val left = (it.counts[key] ?: 1) - 1
                it.copy(counts = if (left > 0) it.counts + (key to left) else it.counts - key)
            }
        }
    }

    fun wake() = viewers.update { it.copy(wake = it.wake + 1) }

    companion object {
        const val INBOX = ""
        const val RENEW_MS = 75_000L
        const val RETRY_MS = 15_000L
        const val LINGER_MS = 3_000L
    }
}
