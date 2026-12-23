// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import java.io.File

/**
 * Recorded files from the watch. A file and the request that needs it travel
 * separately and arrive in either order; neither ever blocks a thread here.
 */
internal class WearVoiceInbox(private val directory: File, private val now: () -> Long = System::currentTimeMillis) {
    private val receiving = HashMap<String, Int>()
    private val waiting = HashMap<String, MutableList<(File?) -> Unit>>()

    /** The id is a file name here, so only a checked one is accepted. */
    fun target(actionId: String): File {
        require(WearPaths.isToken(actionId))
        return File(directory, actionId)
    }

    @Synchronized
    fun begin(actionId: String) {
        receiving[actionId] = (receiving[actionId] ?: 0) + 1
    }

    fun finish(actionId: String) {
        val (ready, file) = synchronized(this) {
            val left = (receiving[actionId] ?: 1) - 1
            if (left > 0) receiving[actionId] = left else receiving.remove(actionId)
            val file = target(actionId).takeIf { it.isFile }
            // A broken transfer beside one that still runs decides nothing.
            if (file == null && left > 0) return
            waiting.remove(actionId).orEmpty() to file
        }
        ready.forEach { it(file) }
    }

    /**
     * Calls [use] once, with the complete file or with null when its transfer
     * failed or [expire] was called first. A file from an earlier attempt of
     * the same action is the same recording.
     */
    fun whenComplete(actionId: String, use: (File?) -> Unit) {
        val file = synchronized(this) {
            target(actionId).takeIf { it.isFile } ?: run {
                waiting.getOrPut(actionId) { ArrayList() }.add(use)
                return
            }
        }
        use(file)
    }

    /** Gives up waiting for a file that has not even started to arrive. */
    fun expire(actionId: String, use: (File?) -> Unit) {
        val stillWaiting = synchronized(this) {
            val list = waiting[actionId] ?: return
            list.remove(use).also { if (list.isEmpty()) waiting.remove(actionId) }
        }
        if (stillWaiting) use(null)
    }

    /** Dart deletes what it has sent; this removes what no request ever claimed. */
    fun sweep() {
        val oldest = now() - KEEP_MS
        directory.listFiles()?.filter { it.lastModified() < oldest }?.forEach { it.delete() }
    }

    companion object { const val KEEP_MS = 60 * 60_000L }
}
