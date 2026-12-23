// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.surface

import android.content.ComponentName
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.wear.protolayout.ActionBuilders
import androidx.wear.protolayout.DimensionBuilders.expand
import androidx.wear.protolayout.LayoutElementBuilders.HORIZONTAL_ALIGN_START
import androidx.wear.protolayout.LayoutElementBuilders.LayoutElement
import androidx.wear.protolayout.ModifiersBuilders.Clickable
import androidx.wear.protolayout.layout.box
import androidx.wear.protolayout.layout.column
import androidx.wear.protolayout.layout.imageResource
import androidx.wear.protolayout.layout.inlineImageResource
import androidx.wear.protolayout.material3.ButtonDefaults.filledTonalButtonColors
import androidx.wear.protolayout.material3.ColorScheme
import androidx.wear.protolayout.material3.MaterialScope
import androidx.wear.protolayout.material3.Typography
import androidx.wear.protolayout.material3.avatarButton
import androidx.wear.protolayout.material3.avatarImage
import androidx.wear.protolayout.material3.primaryLayout
import androidx.wear.protolayout.material3.text
import androidx.wear.protolayout.material3.textEdgeButton
import androidx.wear.protolayout.modifiers.LayoutModifier
import androidx.wear.protolayout.modifiers.background
import androidx.wear.protolayout.modifiers.clickable
import androidx.wear.protolayout.modifiers.clip
import androidx.wear.protolayout.modifiers.contentDescription
import androidx.wear.protolayout.types.argb
import androidx.wear.protolayout.types.layoutString
import androidx.wear.tiles.Material3TileService
import androidx.wear.tiles.RequestBuilders.TileRequest
import androidx.wear.tiles.TileBuilders.Tile
import androidx.wear.tiles.tile
import androidx.wear.protolayout.TimelineBuilders.Timeline
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.WatchGraph

/** Up to three recent chats that are not muted; a tap opens the chat. */
class ChatsTileService : Material3TileService(allowDynamicTheme = false, defaultColorScheme = COLORS) {

    override suspend fun MaterialScope.tileResponse(requestParams: TileRequest): Tile {
        val state = withContext(Dispatchers.IO) { Surfaces.read(this@ChatsTileService) }
        val avatars = withContext(Dispatchers.IO) { avatars(state) }
        val token = withContext(Dispatchers.IO) { WatchGraph.launchToken(applicationContext) }
        return tile(Timeline.fromLayoutElement(layout(state, avatars, token)))
    }

    private fun avatars(state: SurfaceState): Map<String, ByteArray> {
        val store = WatchGraph.store(this)
        return (state as? SurfaceState.Chats)?.chats.orEmpty().mapNotNull { chat ->
            chat.avatar?.let { ref -> store.anyImage(ref)?.let(::avatarPng) }?.let { chat.id to it }
        }.toMap()
    }
}

/** Two rows fit the 40 mm watch with full-size touch targets, three the 44 mm one. */
internal const val THREE_ROWS_FROM_DP = 225
private const val AVATAR_PX = 72

private val COLORS = ColorScheme(
    primary = 0xFF0A7CFF.toInt().argb,
    onPrimary = 0xFFFFFFFF.toInt().argb,
    primaryContainer = 0xFF0E5BB4.toInt().argb,
    onPrimaryContainer = 0xFFFFFFFF.toInt().argb,
    surfaceContainer = 0xFF252525.toInt().argb,
    onSurface = 0xFFFFFFFF.toInt().argb,
    onSurfaceVariant = 0xFFB8B8B8.toInt().argb,
)

internal fun MaterialScope.layout(
    state: SurfaceState,
    avatars: Map<String, ByteArray>,
    token: String,
): LayoutElement = when (state) {
    is SurfaceState.Hidden -> notice("Content hidden", if (state.unread > 0) "${unreadLabel(state.unread)} unread" else "Open ChatLoom")
    is SurfaceState.CountOnly -> notice(
        when (state.unread) {
            0 -> "No unread chats"
            1 -> "1 unread chat"
            else -> "${unreadLabel(state.unread)} unread chats"
        },
        "Open ChatLoom",
    )
    SurfaceState.Empty -> notice("No recent chats", "Open ChatLoom")
    is SurfaceState.Chats -> if (state.chats.isEmpty()) {
        notice("No recent chats", "${unreadLabel(state.unread)} unread")
    } else {
        val rows = if (deviceConfiguration.screenHeightDp >= THREE_ROWS_FROM_DP) 3 else 2
        primaryLayout(
            titleSlot = { text("ChatLoom".layoutString) },
            mainSlot = {
                column(
                    *state.chats.take(rows).flatMapIndexed { index, chat ->
                        listOfNotNull(gap().takeIf { index > 0 }, row(chat, avatars[chat.id], token))
                    }.toTypedArray(),
                    width = expand(),
                    height = expand(),
                )
            },
            onClick = openApp(),
        )
    }
}

private fun gap() = androidx.wear.protolayout.LayoutElementBuilders.Spacer.Builder()
    .setHeight(androidx.wear.protolayout.DimensionBuilders.dp(4f)).build()

private fun MaterialScope.notice(title: String, detail: String): LayoutElement = primaryLayout(
    titleSlot = { text("ChatLoom".layoutString) },
    mainSlot = {
        column(
            text(title.layoutString, typography = Typography.TITLE_MEDIUM, maxLines = 2),
            text(detail.layoutString, typography = Typography.BODY_MEDIUM, color = colorScheme.onSurfaceVariant, maxLines = 2),
        )
    },
    bottomSlot = {
        textEdgeButton(onClick = openApp(), modifier = LayoutModifier.contentDescription("Open ChatLoom")) { text("Open".layoutString) }
    },
    onClick = openApp(),
)

private fun MaterialScope.row(chat: Chat, avatar: ByteArray?, token: String): LayoutElement {
    val detail = chat.tileDetail()
    return avatarButton(
        onClick = openChat(chat.id, token),
        modifier = LayoutModifier.contentDescription(
            listOf(chat.title, if (chat.unread > 0) "${chat.unread} unread" else "", detail).filter { it.isNotEmpty() }.joinToString(", "),
        ),
        height = expand(),
        colors = filledTonalButtonColors(),
        horizontalAlignment = HORIZONTAL_ALIGN_START,
        labelContent = { text(chat.tileTitle().layoutString, maxLines = 1) },
        secondaryLabelContent = if (detail.isEmpty()) null else ({ text(detail.layoutString, maxLines = 1) }),
        avatarContent = {
            if (avatar != null) {
                avatarImage(resource = imageResource(inlineImage = inlineImageResource(avatar, AVATAR_PX, AVATAR_PX)))
            } else {
                box(
                    text(initialOf(chat.title).layoutString, color = colorScheme.onPrimaryContainer),
                    width = expand(),
                    height = expand(),
                    modifier = LayoutModifier.background(colorScheme.primaryContainer).clip(shapes.full),
                )
            }
        },
    )
}

private val ACTIVITY = ComponentName("pl.personal.chat", Surfaces.ACTIVITY)

// The clickable's id is what the renderer reports back and logs; it must not be the chat.
private fun openApp(): Clickable = clickable(ActionBuilders.launchAction(ACTIVITY), id = "open")

private fun openChat(chatId: String, token: String): Clickable = clickable(
    ActionBuilders.launchAction(
        ACTIVITY,
        mapOf(
            Surfaces.EXTRA_CHAT_ID to ActionBuilders.stringExtra(chatId),
            Surfaces.EXTRA_LAUNCH_TOKEN to ActionBuilders.stringExtra(token),
        ),
    ),
    id = "open",
)

/** Small and in one format, whatever the phone sent: the whole tile has a size limit. */
private fun avatarPng(encoded: ByteArray): ByteArray? {
    val bitmap = BitmapFactory.decodeByteArray(encoded, 0, encoded.size) ?: return null
    val side = minOf(bitmap.width, bitmap.height)
    val square = Bitmap.createBitmap(bitmap, (bitmap.width - side) / 2, (bitmap.height - side) / 2, side, side)
    val small = Bitmap.createScaledBitmap(square, AVATAR_PX, AVATAR_PX, true)
    return ByteArrayOutputStream().also { small.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
}
