// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chats

import androidx.compose.animation.core.snap
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Search
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnScope
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Button
import androidx.wear.compose.material3.ButtonDefaults
import androidx.wear.compose.material3.CircularProgressIndicator
import androidx.wear.compose.material3.FilledTonalIconButton
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.IconButtonDefaults
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.rememberTransformationSpec
import androidx.wear.compose.material3.lazy.transformedHeight
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.ScreenTitle
import pl.personal.chatloom.wear.ui.components.SkeletonRow
import pl.personal.chatloom.wear.ui.components.StatusTimeText
import pl.personal.chatloom.wear.ui.components.WakingNote
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.components.rememberTextInput
import pl.personal.chatloom.wear.ui.state.Blocked
import pl.personal.chatloom.wear.ui.state.BlockedScreen
import pl.personal.chatloom.wear.ui.state.EmptyScreen
import pl.personal.chatloom.wear.ui.state.GuardContent
import pl.personal.chatloom.wear.ui.state.blocked
import pl.personal.chatloom.wear.ui.state.offline
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

fun InboxFilter.label() = when (this) {
    InboxFilter.Main -> "Main"
    InboxFilter.Unread -> "Unread"
    InboxFilter.Aside -> "Aside"
    InboxFilter.Requests -> "Requests"
}

@Composable
fun ChatsScreen(
    model: ChatsViewModel,
    onChat: (String) -> Unit,
    onActions: (String) -> Unit,
    onFilter: () -> Unit,
    onSearch: (String) -> Unit,
) {
    val app = LocalApp.current
    val state by model.state.collectAsStateWithLifecycle()
    val paging by model.paging.collectAsStateWithLifecycle()
    val link by app.repository.link.collectAsStateWithLifecycle()
    val hello by app.repository.hello.collectAsStateWithLifecycle()
    val retrying by model.retrying.collectAsStateWithLifecycle()
    val inbox = state.inbox.value
    // Another filter starts empty; that is no content taken back.
    key(state.filter) { GuardContent(state.inbox, inbox?.hidden == true) }
    LaunchedEffect(state.inbox, app.closed) { app.inboxAnswered(state.inbox) }
    val block = app.closed?.blocked() ?: blocked(state.inbox, link, hello.hidden || inbox?.hidden == true)
    if (block != null && block != Blocked.Loading) {
        BlockedScreen(block, retrying, model::retry)
        return
    }
    val search = rememberTextInput("Search by name", search = true, onText = onSearch)
    key(state.filter) {
        ChatList(
            loaded = state.inbox,
            offline = link.offline,
            onChat = onChat,
            onActions = onActions,
            paging = paging,
            onMore = model::loadMore,
            header = {
                item(key = "filter") { FilterRow(state.filter, onFilter, search) }
                if (inbox != null && inbox.chats.isEmpty() && !state.inbox.stale) {
                    item(key = "empty") { EmptyLine(state.filter) }
                }
            },
        )
    }
}

@Composable
private fun EmptyLine(filter: InboxFilter) {
    Text(
        when (filter) {
            InboxFilter.Main -> "No chats yet"
            InboxFilter.Unread -> "All caught up"
            InboxFilter.Aside -> "Nothing set aside"
            InboxFilter.Requests -> "No requests"
        },
        Modifier.padding(top = 30.dp),
        style = Type.Label,
        color = Ink.TextSecondary,
        textAlign = TextAlign.Center,
    )
}

@Composable
private fun FilterRow(filter: InboxFilter, onFilter: () -> Unit, onSearch: () -> Unit) {
    val quiet = Ink.Surface
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        Button(
            onClick = onFilter,
            modifier = Modifier.heightIn(min = 48.dp).widthIn(min = 84.dp, max = 116.dp)
                .semantics { contentDescription = "Chat list"; stateDescription = filter.label() },
            shape = Radius.Pill,
            colors = ButtonDefaults.buttonColors(containerColor = quiet, contentColor = Ink.Text),
            contentPadding = androidx.compose.foundation.layout.PaddingValues(start = 16.dp, end = 8.dp),
        ) {
            Text(filter.label(), Modifier.weight(1f, fill = false), style = Type.Label, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(Icons.Filled.ArrowDropDown, null, Modifier.size(20.dp), tint = Ink.TextSecondary)
        }
        FilledTonalIconButton(
            onClick = onSearch,
            modifier = Modifier.size(48.dp),
            colors = IconButtonDefaults.filledTonalIconButtonColors(containerColor = quiet, contentColor = Ink.TextSecondary),
        ) { Icon(Icons.Outlined.Search, "Search by name", Modifier.size(22.dp)) }
    }
}

/** The rows shared by the inbox and by search. */
@Composable
private fun ChatList(
    loaded: Loaded<Inbox>,
    offline: Boolean,
    onChat: (String) -> Unit,
    onActions: (String) -> Unit,
    paging: Paging = Paging.Idle,
    onMore: () -> Unit = {},
    header: TransformingLazyColumnScope.() -> Unit,
) {
    val app = LocalApp.current
    val chats: List<Chat>? = loaded.value?.chats
    // An empty cached list says nothing yet; keep the skeleton until the phone answers.
    val loading = chats == null || (chats.isEmpty() && loaded.stale && !offline)
    LaunchedEffect(chats) { chats?.forEach { app.known[it.id] = it } }

    val list = rememberTransformingLazyColumnState()
    val spec = rememberTransformationSpec()
    val still = LocalReduceMotion.current

    // A new message lifts its chat to the top; whoever rests at the top should see that.
    var atTop by remember { mutableStateOf(true) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress }.collect { moving -> if (!moving) atTop = !list.canScrollBackward }
    }
    LaunchedEffect(chats?.firstOrNull()?.id) { if (atTop && list.canScrollBackward) list.scrollToItem(0) }

    val hasMore = loaded.value?.hasMore == true
    LaunchedEffect(hasMore, paging, chats?.size) {
        if (!hasMore || paging != Paging.Idle) return@LaunchedEffect
        snapshotFlow { (list.layoutInfo.visibleItems.lastOrNull()?.index ?: 0) >= list.layoutInfo.totalItemsCount - 4 }
            .collect { near -> if (near && list.layoutInfo.totalItemsCount > 0) onMore() }
    }

    ScreenScaffold(list, timeText = { StatusTimeText(if (offline) "Offline" else null) }) { padding ->
        TransformingLazyColumn(Modifier.fillMaxSize(), list, padding, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            header()
            if (loading) {
                items(4, key = { "skeleton$it" }) {
                    SkeletonRow(if (it == 0) Modifier.semantics { contentDescription = "Loading chats" } else Modifier)
                }
            } else {
                items(chats.orEmpty().size, key = { chats!![it].id }, contentType = { "chat" }) { index ->
                    val chat = chats!![index]
                    ChatRow(
                        chat,
                        onOpen = { onChat(chat.id) },
                        onActions = { onActions(chat.id) },
                        modifier = Modifier.transformedHeight(this, spec)
                            .animateItem(placementSpec = if (still) snap() else ItemPlacement),
                        transformation = SurfaceTransformation(spec),
                    )
                }
                if (hasMore) item(key = "more") { MoreRow(paging, onMore) }
            }
        }
        WakingNote(loading, Modifier.align(Alignment.BottomCenter))
    }
}

private val ItemPlacement = androidx.compose.animation.core.spring(
    stiffness = androidx.compose.animation.core.Spring.StiffnessMedium,
    visibilityThreshold = androidx.compose.ui.unit.IntOffset(1, 1),
)

@Composable
private fun MoreRow(paging: Paging, onRetry: () -> Unit) {
    if (paging == Paging.Failed) {
        ActionButton("Couldn't load more", onRetry, icon = Icons.Outlined.Refresh, secondary = "Tap to try again")
    } else {
        Column(Modifier.padding(12.dp), Arrangement.spacedBy(6.dp), Alignment.CenterHorizontally) {
            CircularProgressIndicator(Modifier.size(24.dp).semantics { contentDescription = "Loading more chats" })
            if (rememberSlow(paging == Paging.Loading)) Text(WakingPhone, style = Type.Meta, color = Ink.TextSecondary)
        }
    }
}

@Composable
fun SearchScreen(model: SearchViewModel, query: String, onChat: (String) -> Unit, onActions: (String) -> Unit) {
    val app = LocalApp.current
    val loaded by model.state.collectAsStateWithLifecycle()
    val link by app.repository.link.collectAsStateWithLifecycle()
    val hello by app.repository.hello.collectAsStateWithLifecycle()
    LaunchedEffect(loaded.error) { loaded.error?.let(app::report) }
    // A failed search can be repeated, so only its own answer decides here.
    val block = blocked(loaded, pl.personal.chatloom.wear.data.Link.Connected, hello.hidden || loaded.value?.hidden == true)
    when {
        block != null && block != Blocked.Loading -> BlockedScreen(block, onRetry = model::search)
        loaded.value?.chats?.isEmpty() == true -> EmptyScreen("No chats found", "Nothing matches \"$query\".")
        else -> ChatList(loaded, link.offline, onChat, onActions) { item(key = "title") { ScreenTitle(query) } }
    }
}

@Composable
fun FilterScreen(selected: InboxFilter, unread: Int, onSelect: (InboxFilter) -> Unit) {
    val list = rememberTransformingLazyColumnState()
    val spec = rememberTransformationSpec()
    ScreenScaffold(list) { padding ->
        TransformingLazyColumn(Modifier.fillMaxSize(), list, padding) {
            item { ScreenTitle("Show") }
            items(InboxFilter.entries.size) { index ->
                val filter = InboxFilter.entries[index]
                Button(
                    onClick = { onSelect(filter) },
                    modifier = Modifier.fillMaxSize().heightIn(min = 48.dp).transformedHeight(this, spec)
                        .semantics { stateDescription = if (filter == selected) "Selected" else "" },
                    shape = Radius.Row,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = if (filter == selected) Ink.Border else Ink.Surface, contentColor = Ink.Text,
                    ),
                    transformation = SurfaceTransformation(spec),
                ) {
                    Text(filter.label(), Modifier.weight(1f), style = Type.Label)
                    if (filter == InboxFilter.Unread && unread > 0) Text("$unread", style = Type.Meta, color = Ink.TextSecondary)
                    if (filter == selected) {
                        Spacer(Modifier.width(6.dp))
                        Icon(Icons.Outlined.Check, null, Modifier.size(18.dp))
                    }
                }
            }
        }
    }
}
