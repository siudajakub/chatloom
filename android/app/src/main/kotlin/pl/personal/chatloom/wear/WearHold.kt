// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

/**
 * Work that is not finished yet. [WearBridge] keeps the phone awake and the
 * listener service in place from the first piece to the last; nothing waits on
 * a thread for it, so a slow request never holds up the events behind it.
 */
internal class WearHold {
    private val lock = Any()
    private val open = HashSet<Any>()

    /** Told outside the lock, and only when the first piece begins or the last one ends. */
    @Volatile
    var onChange: () -> Unit = {}

    fun begin(): Any {
        val work = Any()
        val first = synchronized(lock) { open.add(work); open.size == 1 }
        if (first) onChange()
        return work
    }

    /** Ending twice is harmless: an answer and its timeout may both do it. */
    fun end(work: Any) {
        val last = synchronized(lock) { open.remove(work) && open.isEmpty() }
        if (last) onChange()
    }

    val isBusy get() = synchronized(lock) { open.isNotEmpty() }
}
