// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.outage

import android.content.Context

/**
 * What the watcher keeps between runs, in the app's private preferences. The
 * token only reads a status without content, so it needs no keystore; it is
 * never logged and leaves only for the gateway.
 */
internal class OutageStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("outage_watch", Context.MODE_PRIVATE)

    val enabled get() = prefs.getBoolean(ENABLED, false)
    val base get() = prefs.getString(BASE, null)
    val token get() = prefs.getString(TOKEN, null)
    val checkedAt get() = if (prefs.contains(CHECKED)) prefs.getLong(CHECKED, 0) else null
    val state get() = OutageState.parse(prefs.getString(STATE, null))

    /** Off, not set up yet, or waiting for a new token. */
    val watching get() = enabled && base != null && token != null

    fun setEnabled(value: Boolean) = prefs.edit().putBoolean(ENABLED, value).apply()

    fun configure(base: String, token: String) = prefs.edit().putString(BASE, base).putString(TOKEN, token).apply()

    /** The gateway no longer knows the token (401). Dart sees none and asks for another. */
    fun refused() = prefs.edit().remove(TOKEN).apply()

    fun checked(at: Long, state: OutageState) =
        prefs.edit().putLong(CHECKED, at).putString(STATE, state.toJson()).apply()

    fun shown(state: OutageState) = prefs.edit().putString(STATE, state.toJson()).apply()

    /** Forgets the outages, keeps the setup. */
    fun reset() = prefs.edit().remove(CHECKED).remove(STATE).apply()

    /** The account left this phone. */
    fun clear() = prefs.edit().remove(BASE).remove(TOKEN).remove(CHECKED).remove(STATE).apply()

    private companion object {
        const val ENABLED = "enabled"
        const val BASE = "base"
        const val TOKEN = "token"
        const val CHECKED = "checkedAt"
        const val STATE = "state"
    }
}
