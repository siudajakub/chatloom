// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chats

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.NotificationsOff
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.material3.Card
import androidx.wear.compose.material3.CardDefaults
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.ui.LocalNow
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.Times
import pl.personal.chatloom.wear.ui.components.Avatar
import pl.personal.chatloom.wear.ui.components.UnreadMark
import pl.personal.chatloom.wear.ui.components.networkName
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

@Composable
fun ChatRow(
    chat: Chat,
    onOpen: () -> Unit,
    onActions: () -> Unit,
    modifier: Modifier = Modifier,
    transformation: SurfaceTransformation? = null,
) {
    val palette = LocalPalette.current
    val now = LocalNow.current
    val times = LocalTimes.current
    // As on the phone: a muted chat keeps its bold name but asks for no attention.
    val loud = chat.isUnread && !chat.muted
    val spoken = spokenRow(chat, times, now)
    Card(
        onClick = onOpen,
        onLongClick = onActions,
        onLongClickLabel = "Chat options",
        modifier = modifier.fillMaxWidth().heightIn(min = 58.dp),
        shape = Radius.Row,
        colors = CardDefaults.cardColors(containerColor = if (loud) palette.accentTint else Ink.Surface, contentColor = Ink.Text),
        contentPadding = PaddingValues(start = 10.dp, end = 12.dp, top = 9.dp, bottom = 9.dp),
        transformation = transformation,
    ) {
        Row(Modifier.clearAndSetSemantics { contentDescription = spoken }, verticalAlignment = Alignment.CenterVertically) {
            Avatar(chat.title, chat.avatar, chat.networks, 38.dp)
            Spacer(Modifier.width(11.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(1.dp)) {
                // The name has the line to itself: on 198 dp every mark beside it costs letters.
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        chat.title.ifBlank { "Unknown" },
                        Modifier.weight(1f, fill = false),
                        style = if (chat.isUnread) Type.NameStrong else Type.Name,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (chat.pinned) QuietMark(Icons.Filled.PushPin)
                    if (chat.muted) QuietMark(Icons.Filled.NotificationsOff)
                }
                Row(verticalAlignment = if (chat.isUnread) Alignment.CenterVertically else Alignment.Top) {
                    Text(
                        previewLine(chat),
                        Modifier.weight(1f),
                        style = Type.Preview,
                        color = if (loud) Ink.Text else Ink.TextSecondary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Column(Modifier.padding(start = 6.dp), horizontalAlignment = Alignment.End) {
                        Text(times.age(chat.ts, now), style = Type.Meta, color = if (loud) palette.accent else Ink.TextTertiary, maxLines = 1)
                        if (chat.isUnread) UnreadMark(chat.unread, chat.muted)
                    }
                }
            }
        }
    }
}

@Composable
private fun QuietMark(icon: ImageVector) = Icon(icon, null, Modifier.padding(start = 4.dp).size(11.dp), tint = Ink.TextTertiary)

private fun previewLine(chat: Chat) = chat.previewSender?.takeIf { it.isNotBlank() }?.let { "$it: ${chat.preview}" } ?: chat.preview

private fun spokenRow(chat: Chat, times: Times, now: Long): String = listOfNotNull(
    chat.title.ifBlank { "Unknown" },
    chat.networks.mapNotNull(::networkName).joinToString(" and ").ifEmpty { null },
    when {
        chat.unread > 0 -> "${chat.unread} unread"
        chat.markedUnread -> "marked unread"
        else -> null
    },
    previewLine(chat).ifBlank { null },
    times.spokenAge(chat.ts, now).ifEmpty { null },
    "pinned".takeIf { chat.pinned },
    "muted".takeIf { chat.muted },
).joinToString(", ")
