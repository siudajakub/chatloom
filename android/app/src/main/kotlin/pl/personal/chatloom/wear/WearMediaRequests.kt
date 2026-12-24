// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

/**
 * Which `media` requests may still get their file. Dart can give up on a
 * request, or find that its content must stay hidden, while the file is on its
 * way here: after an error has been answered nothing may leave any more.
 */
internal class WearMediaRequests {
    private class Entry {
        var claimed = false
        var answered = false
        var ended = false
        var cancel: (() -> Unit)? = null
    }

    private val entries = HashMap<Pair<String, String>, Entry>()

    @Synchronized
    fun asked(node: String, id: String) {
        entries[node to id] = Entry()
    }

    /** One file per request, and only while its answer is open. */
    @Synchronized
    fun claim(node: String, id: String): Boolean {
        val entry = entries[node to id] ?: return false
        if (entry.claimed || entry.answered) return false
        entry.claimed = true
        return true
    }

    @Synchronized
    fun mayLeave(node: String, id: String): Boolean = entries[node to id]?.claimed == true

    /** [cancel] stops the transfer. False when it must not even start. */
    @Synchronized
    fun started(node: String, id: String, cancel: () -> Unit): Boolean {
        val entry = entries[node to id] ?: return false
        entry.cancel = cancel
        return true
    }

    /** After a good answer a transfer that has been claimed goes on; after an error it ends here. */
    fun answered(node: String, id: String, ok: Boolean) {
        val cancel = synchronized(this) {
            val entry = entries[node to id] ?: return
            if (ok && entry.claimed && !entry.ended) {
                entry.answered = true
                return
            }
            entries.remove(node to id)
            entry.cancel.takeUnless { ok }
        }
        cancel?.invoke()
    }

    /** The file has been written, or never will be. An error may still follow and close the channel. */
    @Synchronized
    fun ended(node: String, id: String) {
        val entry = entries[node to id] ?: return
        if (entry.answered) entries.remove(node to id) else entry.ended = true
    }

    /** The rules have changed: whatever was asked for before gets no file, sent halfway or not begun. */
    fun refuseAll() {
        val cancels = synchronized(this) { entries.values.mapNotNull { it.cancel }.also { entries.clear() } }
        cancels.forEach { it() }
    }
}
