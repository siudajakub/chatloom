// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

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

    /** The current run, or a new one: for callers that only need an answer, not a newer one. */
    @Synchronized
    fun ensure(): Job = running?.takeIf { it.isActive } ?: kick()

    @Synchronized
    private fun more(): Boolean {
        if (!again) running = null
        return again.also { again = false }
    }
}
