// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chats

import androidx.compose.animation.core.snap
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.Mic
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.Search
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.TransformingLazyColumnScope
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Button
import androidx.wear.compose.material3.ButtonDefaults
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.transformedHeight
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.ui.Fixed
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.ScreenTitle
import pl.personal.chatloom.wear.ui.components.SkeletonAfterMs
import pl.personal.chatloom.wear.ui.components.SkeletonRow
import pl.personal.chatloom.wear.ui.components.Spinner
import pl.personal.chatloom.wear.ui.components.StatusTimeText
import pl.personal.chatloom.wear.ui.components.StayAtTop
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.WakingText
import pl.personal.chatloom.wear.ui.components.listPadding
import pl.personal.chatloom.wear.ui.components.rememberDictation
import pl.personal.chatloom.wear.ui.components.rememberRowSpec
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.components.rememberTextInput
import pl.personal.chatloom.wear.ui.components.rememberWaited
import pl.personal.chatloom.wear.ui.components.roundRow
import pl.personal.chatloom.wear.ui.components.rowHeight
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.Blocked
import pl.personal.chatloom.wear.ui.state.BlockedScreen
import pl.personal.chatloom.wear.ui.state.GuardContent
import pl.personal.chatloom.wear.ui.state.blocked
import pl.personal.chatloom.wear.ui.state.closes
import pl.personal.chatloom.wear.ui.state.failureText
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
    onSearch: () -> Unit,
) {
    val app = LocalApp.current
    val state by model.state.collectAsStateWithLifecycle()
    val paging by model.paging.collectAsStateWithLifecycle()
    val link by app.repository.link.collectAsStateWithLifecycle()
    val hidden by app.repository.hello.select { it.hidden }
    val inbox = state.inbox.value
    // Another filter starts empty; that is no content taken back.
    key(state.filter) { GuardContent(state.inbox, inbox?.hidden == true) }
    LaunchedEffect(state.inbox, app.closed) { app.inboxAnswered(state.inbox) }
    val block = app.closed?.blocked() ?: blocked(state.inbox, link, hidden || inbox?.hidden == true)
    if (block != Blocked.Loading) SideEffect { app.ready = true }
    if (block != null && block != Blocked.Loading) {
        val retrying by model.retrying.collectAsStateWithLifecycle()
        BlockedScreen(block, retrying, model::retry)
        return
    }
    key(state.filter) {
        ChatList(
            loaded = state.inbox,
            offline = link.offline,
            onChat = onChat,
            onActions = onActions,
            paging = paging,
            onMore = model::loadMore,
            header = {
                item(key = "filter") { FilterRow(state.filter, onFilter, onSearch) }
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

/** Two quiet controls: 40 dp to look at, 48 dp to hit. */
@Composable
private fun FilterRow(filter: InboxFilter, onFilter: () -> Unit, onSearch: () -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Chip(
            onFilter, 82.dp, Modifier.widthIn(max = 122.dp).semantics { contentDescription = "Chat list"; stateDescription = filter.label() },
            PaddingValues(start = 16.dp, end = 8.dp),
        ) {
            Text(filter.label(), Modifier.weight(1f, fill = false), style = Type.Label, color = Ink.Text, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(Icons.Filled.ArrowDropDown, null, Modifier.size(20.dp), tint = Ink.TextSecondary)
        }
        Chip(onSearch, 42.dp, Modifier.semantics { contentDescription = "Search by name" }) {
            Icon(Icons.Outlined.Search, null, Modifier.size(22.dp), tint = Ink.TextSecondary)
        }
    }
}

@Composable
private fun Chip(onClick: () -> Unit, minWidth: Dp, modifier: Modifier, padding: PaddingValues = PaddingValues(0.dp), content: @Composable RowScope.() -> Unit) {
    Box(modifier.heightIn(min = 48.dp).clip(Radius.Pill).clickable(role = Role.Button, onClick = onClick).padding(horizontal = 3.dp), Alignment.Center) {
        Row(
            Modifier.widthIn(min = minWidth).heightIn(min = 40.dp).clip(Radius.Pill).background(Ink.Surface).padding(padding),
            Arrangement.Center, Alignment.CenterVertically, content,
        )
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
    // A chat named twice would be two rows with one key, which the list does not survive.
    val chats: List<Chat>? = remember(loaded.value) { loaded.value?.chats?.distinctBy { it.id } }
    // An empty cached list says nothing yet; keep the skeleton until the phone answers.
    val loading = chats == null || (chats.isEmpty() && loaded.stale && !offline)
    LaunchedEffect(chats) { chats?.forEach { app.known[it.id] = it } }

    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    val still = LocalReduceMotion.current

    // A new message lifts its chat to the top; whoever rests at the top should see that.
    StayAtTop(list, chats?.firstOrNull()?.id)

    val hasMore = loaded.value?.hasMore == true
    LaunchedEffect(hasMore, paging, chats?.size) {
        if (!hasMore || paging != Paging.Idle) return@LaunchedEffect
        snapshotFlow { (list.layoutInfo.visibleItems.lastOrNull()?.index ?: 0) >= list.layoutInfo.totalItemsCount - 4 }
            .collect { near -> if (near && list.layoutInfo.totalItemsCount > 0) onMore() }
    }

    // Stored chats need no placeholder, and a phone that does not answer needs words instead.
    val waiting = rememberWaited(loading, SkeletonAfterMs)
    val slow = rememberSlow(loading)
    ScreenScaffold(list, timeText = { StatusTimeText(if (offline) "Offline" else null) }) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(extraTop = 3.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            header()
            when {
                slow -> item(key = "waking") { WakingText(Modifier.padding(top = 18.dp)) }
                loading && !waiting -> Unit
                loading -> items(3, key = { "skeleton$it" }) {
                    SkeletonRow(if (it == 0) roundRow(spec).semantics { contentDescription = "Loading chats" } else roundRow(spec))
                }
                else -> {
                    items(chats.orEmpty().size, key = { chats!![it].id }, contentType = { "chat" }) { index ->
                        val modifier = remember(this, spec, still) {
                            Modifier.transformedHeight(this, spec).animateItem(placementSpec = if (still) snap() else ItemPlacement)
                        }
                        ChatRow(Fixed(chats!![index]), onChat, onActions, modifier, remember(this, spec) { SurfaceTransformation(spec) })
                    }
                    if (hasMore) item(key = "more") { MoreRow(paging, onMore) }
                }
            }
        }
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
            // Before the request there is nothing to wait for: the row is only the end of the list.
            if (paging == Paging.Loading) Spinner(Modifier.size(24.dp).semantics { contentDescription = "Loading more chats" }) else Spacer(Modifier.size(24.dp))
            if (rememberSlow(paging == Paging.Loading)) Text(WakingPhone, style = Type.Meta, color = Ink.TextSecondary)
        }
    }
}

/**
 * Starts with the recent chats, so there is something to tap before, and
 * without, any keyboard. What is typed or said arrives on this same screen.
 */
@Composable
fun SearchScreen(model: SearchViewModel, onChat: (String) -> Unit, onActions: (String) -> Unit) {
    val app = LocalApp.current
    val state by model.state.collectAsStateWithLifecycle()
    val recent by model.recent.collectAsStateWithLifecycle()
    val offline by app.repository.link.select { it.offline }
    val hidden by app.repository.hello.select { it.hidden }
    val type = rememberTextInput("Name", model::search)
    val speak = rememberDictation("Name", model::search)
    // Without a stored list the recent chats have to come from the phone as well.
    val error = state.found.error ?: recent.error?.takeIf { state.query.isEmpty() && recent.value == null }
    GuardContent(recent, recent.value?.hidden == true)
    LaunchedEffect(error) { error?.let(app::report) }
    if (hidden || error?.closes == true) return BlockedScreen(error?.blocked() ?: Blocked.Hidden, onRetry = model::again)

    val shown = when {
        // The chats the watch knows are better than none.
        error != null -> Loaded(recent.value?.named(state.query) ?: Inbox())
        state.query.isEmpty() -> recent.copy(value = recent.value?.copy(hasMore = false))
        else -> state.found
    }
    // Other words, another list: it starts at the top.
    key(state.query) {
        ChatList(shown, offline, onChat, onActions) {
            item(key = "field") { SearchField(state.query, type, speak) }
            val words = when {
                error != null -> failureText(error)
                shown.value?.chats?.isEmpty() != true || shown.stale -> null
                state.query.isEmpty() -> "No chats yet"
                else -> "No chats found"
            }
            if (words != null) item(key = "words") {
                Text(words, Modifier.padding(top = if (error == null) 30.dp else 4.dp, start = 12.dp, end = 12.dp), style = Type.Label, color = Ink.TextSecondary, textAlign = TextAlign.Center)
            }
            if (error != null && state.query.isNotEmpty()) item(key = "again") { ActionButton("Try again", model::again, icon = Icons.Outlined.Refresh) }
        }
    }
}

@Composable
private fun SearchField(query: String, onType: () -> Unit, onSpeak: () -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Chip(
            onType, 92.dp, Modifier.widthIn(max = 122.dp).semantics { contentDescription = "Type a name"; stateDescription = query },
            PaddingValues(horizontal = 12.dp),
        ) {
            if (query.isEmpty()) {
                Icon(Icons.Outlined.Keyboard, null, Modifier.size(20.dp), tint = Ink.TextSecondary)
                Spacer(Modifier.width(6.dp))
            }
            Text(query.ifEmpty { "Name" }, Modifier.weight(1f, fill = false), style = Type.Label, color = if (query.isEmpty()) Ink.TextSecondary else Ink.Text, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Chip(onSpeak, 42.dp, Modifier.semantics { contentDescription = "Say a name" }) {
            Icon(Icons.Outlined.Mic, null, Modifier.size(22.dp), tint = Ink.TextSecondary)
        }
    }
}

@Composable
fun FilterScreen(selected: InboxFilter, unread: Int, onSelect: (InboxFilter) -> Unit) {
    val list = rememberTransformingLazyColumnState()
    val spec = rememberRowSpec()
    ScreenScaffold(list) {
        TransformingLazyColumn(Modifier.fillMaxSize(), list, listPadding(), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            item { ScreenTitle("Show") }
            items(InboxFilter.entries.size) { index ->
                val filter = InboxFilter.entries[index]
                Button(
                    onClick = { onSelect(filter) },
                    modifier = rowHeight(spec).fillMaxWidth().heightIn(min = 48.dp)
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
