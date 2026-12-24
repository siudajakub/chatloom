// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.actions

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Archive
import androidx.compose.material.icons.outlined.Alarm
import androidx.compose.material.icons.outlined.MarkChatRead
import androidx.compose.material.icons.outlined.MarkChatUnread
import androidx.compose.material.icons.outlined.Notifications
import androidx.compose.material.icons.outlined.NotificationsOff
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material.icons.outlined.Smartphone
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.flowWithLifecycle
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.AlertDialog
import androidx.wear.compose.material3.AlertDialogDefaults
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.compose.ui.graphics.vector.ImageVector
import java.time.ZonedDateTime
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.mapNotNull
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.ScreenTitle
import pl.personal.chatloom.wear.ui.components.listPadding
import pl.personal.chatloom.wear.ui.components.rememberRowSpec
import pl.personal.chatloom.wear.ui.components.rowHeight
import pl.personal.chatloom.wear.ui.theme.Type

private class Item(val label: String, val icon: ImageVector, val danger: Boolean = false, val run: () -> Unit)

@Composable
fun ActionsScreen(chatId: String, onDone: () -> Unit, onLeaveChat: () -> Unit, onMute: () -> Unit, onRemind: () -> Unit) {
    val app = LocalApp.current
    // After a restart nothing is known yet; the conversation itself tells.
    val owner = LocalLifecycleOwner.current
    val chat by produceState(app.known[chatId], app.known[chatId], owner) {
        value = app.known[chatId]
        if (value == null) value = app.repository.thread(chatId).flowWithLifecycle(owner.lifecycle).mapNotNull { it.value?.chat }.first()
    }
    var archiving by remember { mutableStateOf(false) }
    val now = chat ?: Chat(chatId)
    // Shown at once, but only by a tap that really asks the phone, and taken back if it says no.
    val asBefore = { app.update(chatId) { it.copy(unread = now.unread, markedUnread = now.markedUnread) } }
    val items = listOf(
        if (now.isUnread) {
            Item("Mark as read", Icons.Outlined.MarkChatRead) {
                app.act("read:$chatId", "Couldn't mark as read", onFailed = asBefore) {
                    app.update(chatId) { it.copy(unread = 0, markedUnread = false) }
                    markRead(chatId, null)
                }
                onDone()
            }
        } else {
            Item("Mark as unread", Icons.Outlined.MarkChatUnread) {
                app.act("read:$chatId", "Couldn't mark as unread", onFailed = asBefore) {
                    app.update(chatId) { it.copy(markedUnread = true) }
                    // Staying in the chat would read it again at once.
                    onLeaveChat()
                    markUnread(chatId)
                }
            }
        },
        if (now.muted) {
            Item("Unmute", Icons.Outlined.Notifications) {
                app.act("mute:$chatId", "Couldn't unmute", { app.update(chatId) { it.copy(muted = false) } }) { mute(chatId, false) }
                onDone()
            }
        } else {
            Item("Mute", Icons.Outlined.NotificationsOff) { onMute() }
        },
        Item("Remind me", Icons.Outlined.Alarm) { onRemind() },
        Item(if (now.pinned) "Unpin" else "Pin", Icons.Outlined.PushPin) {
            val value = !now.pinned
            app.act("pin:$chatId", if (value) "Couldn't pin" else "Couldn't unpin", { app.update(chatId) { it.copy(pinned = value) } }) { pin(chatId, value) }
            onDone()
        },
        Item("Archive", Icons.Outlined.Archive) { archiving = true },
        Item("Open on phone", Icons.Outlined.Smartphone) {
            app.act("open", "Couldn't open", { app.say("Check your phone") }) { openOnPhone(chatId) }
        },
    )
    ActionList(now.title.ifBlank { "Chat options" }, items)
    AlertDialog(
        visible = archiving,
        onDismissRequest = { archiving = false },
        title = {
            Text(
                "Archive ${now.title.ifBlank { "this chat" }}?", style = Type.Title, textAlign = TextAlign.Center,
                maxLines = 3, overflow = TextOverflow.Ellipsis,
            )
        },
        confirmButton = {
            AlertDialogDefaults.ConfirmButton({
                if (archiving) {
                    archiving = false
                    app.act("archive:$chatId", "Couldn't archive", { app.say("Archived") }) { archive(chatId, true) }
                    onLeaveChat()
                }
            })
        },
    )
}

@Composable
fun MuteScreen(chatId: String, onDone: () -> Unit) {
    val app = LocalApp.current
    val times = LocalTimes.current
    val choices = remember(times) { muteChoices(ZonedDateTime.now(app.services.clock), times) }
    ActionList("Mute", choices.map { choice ->
        Item(choice.label, Icons.Outlined.NotificationsOff) {
            app.act("mute:$chatId", "Couldn't mute", { app.update(chatId) { it.copy(muted = true) }; app.say("Muted") }) { mute(chatId, true, choice.at) }
            onDone()
        }
    })
}

@Composable
fun RemindScreen(chatId: String, onDone: () -> Unit) {
    val app = LocalApp.current
    val times = LocalTimes.current
    val choices = remember(times) { reminderChoices(ZonedDateTime.now(app.services.clock), times) }
    ActionList("Remind me", choices.map { choice ->
        Item(choice.label, Icons.Outlined.Alarm) {
            app.act("remind:$chatId", "Couldn't set the reminder", { app.say("Reminder set") }) { remind(chatId, choice.at!!) }
            onDone()
        }
    })
}

@Composable
private fun ActionList(title: String, items: List<Item>) {
    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item { ScreenTitle(title) }
            items(items.size) { index ->
                val item = items[index]
                ActionButton(
                    item.label, item.run, rowHeight(spec), icon = item.icon, danger = item.danger,
                    transformation = SurfaceTransformation(spec),
                )
            }
        }
    }
}
