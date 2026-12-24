// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * Runs [block] one at a time. A call during a run causes exactly one more run
 * after it, so a burst of change events costs two requests, not twenty, and
 * the last change is never missed.
 */
internal class Refresher(private val scope: CoroutineScope, private val block: suspend () -> Unit) {
    private var running: Job? = null
    private var again = false

    @Synchronized
    fun kick(): Job {
        running?.takeIf { it.isActive }?.let { again = true; return it }
        again = false
        return scope.launch(start = CoroutineStart.LAZY) {
            do block() while (more())
        }.also { running = it; it.start() }
    }

    val isRunning: Boolean
        @Synchronized get() = running?.isActive == true

    /** The current run, or a new one: for callers that only need an answer, not a newer one. */
    @Synchronized
    fun ensure(): Job = running?.takeIf { it.isActive } ?: kick()

    @Synchronized
    private fun more(): Boolean {
        if (!again) running = null
        return again.also { again = false }
    }
}

/**
 * One caller per key does the work, the others wait for its result. The work
 * belongs to that caller: when it is cancelled, the next one takes over, and
 * without callers nothing goes on.
 */
internal class Shared<T> {
    private class Result<T>(val value: T)

    private val running = HashMap<String, CompletableDeferred<Result<T>?>>()

    suspend fun run(key: String, work: suspend () -> T): T {
        while (true) {
            val mine = CompletableDeferred<Result<T>?>()
            val other = synchronized(running) { running.putIfAbsent(key, mine) }
            if (other != null) {
                other.await()?.let { return it.value }
                continue
            }
            var result: Result<T>? = null
            try {
                val value = work()
                result = Result(value)
                return value
            } finally {
                synchronized(running) { running.remove(key) }
                mine.complete(result)
            }
        }
    }
}
