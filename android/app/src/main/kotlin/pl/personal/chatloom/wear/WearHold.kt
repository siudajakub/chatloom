// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

/**
 * Work that is not finished yet, and the wait that keeps the listener service
 * in the middle of a callback meanwhile.
 *
 * WearableListenerService delivers every event on one thread and binds to
 * itself for as long as an event runs or waits there. Returning at once would
 * let the system drop and freeze a background process before Dart has
 * answered; waiting for one answer would block the requests behind it. So the
 * wait covers all open work and ends as soon as another event is queued; that
 * event's own callback then goes on waiting.
 */
internal class WearHold(private val nanoTime: () -> Long = System::nanoTime) {
    private val lock = Object()
    private val open = HashSet<Any>()

    /** Told the new number of open pieces of work, outside the lock. */
    @Volatile
    var onChange: (Int) -> Unit = {}

    fun begin(): Any {
        val work = Any()
        val count = synchronized(lock) { open.add(work); open.size }
        onChange(count)
        return work
    }

    /** Ending twice is harmless: an answer and its timeout may both do it. */
    fun end(work: Any) {
        val count = synchronized(lock) {
            if (!open.remove(work)) return
            lock.notifyAll()
            open.size
        }
        onChange(count)
    }

    val isBusy get() = synchronized(lock) { open.isNotEmpty() }

    /** Ends early once [leave] is true; it is asked again every [POLL_MS] on the calling thread. */
    fun await(maxMs: Long, leave: () -> Boolean) {
        val deadline = nanoTime() + maxMs * 1_000_000
        while (true) {
            if (leave()) return
            synchronized(lock) {
                val left = (deadline - nanoTime()) / 1_000_000
                if (open.isEmpty() || left <= 0) return
                lock.wait(minOf(left, POLL_MS))
            }
        }
    }

    private companion object { const val POLL_MS = 50L }
}
