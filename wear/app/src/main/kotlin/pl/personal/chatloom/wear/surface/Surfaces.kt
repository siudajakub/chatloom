// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import android.app.KeyguardManager
import android.content.ComponentName
import android.content.Context
import android.util.Log
import androidx.wear.tiles.TileService
import androidx.wear.watchface.complications.datasource.ComplicationDataSourceUpdateRequester
import java.security.MessageDigest
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.WatchGraph
import pl.personal.chatloom.wear.data.recentChats

/** The tile and the complication. Both draw the stored inbox and never ask the phone. */
internal object Surfaces {
    /** Extra of MainActivity: the chat to open. */
    const val EXTRA_CHAT_ID = "chatId"

    /** Extra of MainActivity: proves that the chat id is ours, see [WatchGraph.launchToken]. */
    const val EXTRA_LAUNCH_TOKEN = "launchToken"
    const val ACTIVITY = "pl.personal.chatloom.wear.MainActivity"

    fun requestUpdate(context: Context, tile: Boolean, complication: Boolean) {
        try {
            if (tile) TileService.getUpdater(context).requestUpdate(ChatsTileService::class.java)
            if (complication) {
                ComplicationDataSourceUpdateRequester
                    .create(context, ComponentName(context, UnreadComplicationService::class.java))
                    .requestUpdateAll()
            }
        } catch (e: RuntimeException) {
            Log.w("ChatLoomWear", "Surface update failed: ${e.javaClass.simpleName}")
        }
    }

    fun read(context: Context): SurfaceState {
        val store = WatchGraph.store(context)
        val secure = context.getSystemService(KeyguardManager::class.java)?.isDeviceSecure == true
        return surfaceState(store.inbox(InboxFilter.Main), filledSecure = store.filledSecure, secure = secure)
    }
}

internal sealed interface SurfaceState {
    val unread: Int

    data class Hidden(override val unread: Int) : SurfaceState

    /** The user wants no names or text at a glance. */
    data class CountOnly(override val unread: Int) : SurfaceState
    data object Empty : SurfaceState { override val unread = 0 }
    data class Chats(override val unread: Int, val chats: List<Chat>) : SurfaceState
}

internal fun surfaceState(inbox: Inbox?, filledSecure: Boolean?, secure: Boolean): SurfaceState = when {
    inbox == null -> SurfaceState.Empty
    // The lock was removed after this was stored: the phone would hide it now.
    inbox.hidden || (filledSecure == true && !secure) -> SurfaceState.Hidden(inbox.unread)
    !inbox.glance -> SurfaceState.CountOnly(inbox.unread)
    else -> inbox.recentChats().let {
        if (it.isEmpty() && inbox.unread == 0) SurfaceState.Empty else SurfaceState.Chats(inbox.unread, it)
    }
}

/**
 * Stands for what each surface draws: equal values, equal pictures. Kept on
 * disk, because the process often starts only to find out that nothing visible
 * has changed; the tile's part is a hash, so it holds no names or text.
 */
internal data class Drawn(val tile: String, val complication: String)

/** [stored]: the inbox as the surfaces read it, not the longer one on the screens. */
internal fun drawn(stored: Inbox?): Drawn {
    val state = surfaceState(stored, filledSecure = null, secure = true)
    val parts = when (state) {
        is SurfaceState.Hidden -> listOf("hidden", unreadLabel(state.unread))
        is SurfaceState.CountOnly -> listOf("count", unreadLabel(state.unread))
        SurfaceState.Empty -> listOf("empty")
        // With rows, the tile does not draw the total.
        is SurfaceState.Chats -> if (state.chats.isEmpty()) listOf("none", unreadLabel(state.unread))
        else state.chats.flatMap { listOf(it.id, it.title, it.unread, it.tileDetail(), it.avatar) }
    }
    val hash = MessageDigest.getInstance("SHA-256").digest(parts.joinToString("\u0000").toByteArray())
    return Drawn(hash.joinToString("") { "%02x".format(it) }, unreadLabel(state.unread))
}

internal fun Chat.tileTitle(): String = title.ifBlank { "Unknown" }

/** The number in front of the preview; without a preview, [tileDetail] says it in words. */
internal fun Chat.tileCount(): String? = if (unread > 0 && preview.isNotBlank()) unreadLabel(unread) else null

internal fun Chat.tileDetail(): String {
    val text = preview.replace(Regex("\\s+"), " ").trim()
    return when {
        text.isEmpty() && isUnread -> if (unread > 1) "$unread new messages" else "New message"
        text.isEmpty() -> ""
        previewSender != null -> "$previewSender: $text"
        else -> text
    }.take(80)
}

/** Whole user-visible characters: an emoji or a letter with its accents is never cut in half. */
internal fun initialOf(title: String): String {
    val trimmed = title.trimStart()
    if (trimmed.isEmpty()) return "?"
    val end = java.text.BreakIterator.getCharacterInstance().apply { setText(trimmed) }.next()
    return trimmed.substring(0, end).uppercase()
}

internal fun unreadLabel(unread: Int) = when {
    unread <= 0 -> "0"
    unread > 99 -> "99+"
    else -> unread.toString()
}
