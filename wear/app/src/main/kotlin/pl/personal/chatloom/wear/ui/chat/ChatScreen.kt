// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.ArrowDownward
import androidx.compose.material.icons.outlined.MoreHoriz
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathOperation
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.currentStateAsState
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.foundation.LocalScreenIsActive
import androidx.wear.compose.foundation.ScrollInfoProvider
import androidx.wear.compose.foundation.requestFocusOnHierarchyActive
import androidx.wear.compose.foundation.rotary.RotaryScrollableDefaults
import androidx.wear.compose.foundation.rotary.rotaryScrollable
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.ScrollIndicator
import androidx.wear.compose.material3.Text
import kotlin.math.abs
import kotlin.math.sqrt
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Chat
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.LocalTimes
import pl.personal.chatloom.wear.ui.TimedText
import pl.personal.chatloom.wear.ui.chats.Paging
import pl.personal.chatloom.wear.ui.components.LocalAmbient
import pl.personal.chatloom.wear.ui.components.SkeletonAfterMs
import pl.personal.chatloom.wear.ui.components.Spinner
import pl.personal.chatloom.wear.ui.components.StatusTimeText
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.WakingText
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.components.rememberWaited
import pl.personal.chatloom.wear.ui.select
import pl.personal.chatloom.wear.ui.state.Blocked
import pl.personal.chatloom.wear.ui.state.BlockedScreen
import pl.personal.chatloom.wear.ui.state.blocked
import pl.personal.chatloom.wear.ui.state.offline
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.LocalPalette
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

/** Row 0 is the options button below the newest message; it hides under Reply until pulled up. */
private const val Newest = 1

@Composable
fun ChatScreen(
    model: ChatViewModel,
    onReply: () -> Unit,
    onMessage: (String) -> Unit,
    onActions: () -> Unit,
) {
    val app = LocalApp.current
    val loaded by model.thread.collectAsStateWithLifecycle()
    val link by app.repository.link.collectAsStateWithLifecycle()
    val hidden by app.repository.hello.select { it.hidden }
    val chat = loaded.value?.chat ?: app.known[model.chatId]
    when (val block = blocked(loaded, link, hidden)) {
        null -> Conversation(model, loaded, loaded.value!!, link.offline, onReply, onMessage, onActions)
        Blocked.Loading -> LoadingChat(chat)
        else -> {
            val retrying by model.retrying.collectAsStateWithLifecycle()
            BlockedScreen(block, retrying, model::retryLoad)
        }
    }
}

/** For a person whose whole name does not fit above the messages. */
private val Chat.firstName get() = title.substringBefore(' ').takeIf { !group && it.length > 1 }

@Composable
internal fun LoadingChat(chat: Chat?) {
    val waiting = rememberWaited(true, SkeletonAfterMs)
    val slow = rememberSlow(true)
    ScreenScaffold(timeText = { StatusTimeText(null, chat?.title?.ifBlank { null }, chat?.firstName) }) {
        Box(Modifier.fillMaxSize().semantics { contentDescription = "Loading messages" }) {
            if (slow) {
                WakingText(Modifier.align(Alignment.Center))
            } else if (waiting) {
                listOf(.52f to false, .36f to false, .46f to true).forEachIndexed { index, (width, own) ->
                    Box(
                        Modifier.align(if (own) Alignment.TopEnd else Alignment.TopStart)
                            .padding(top = (52 + index * 36).dp, start = 14.dp, end = 14.dp)
                            .fillMaxWidth(width).height(30.dp).clip(Radius.Pill).background(if (own) Ink.Border else Ink.Surface),
                    )
                }
            }
        }
    }
}

@Composable
private fun Conversation(
    model: ChatViewModel,
    loaded: Loaded<Thread>,
    thread: Thread,
    offline: Boolean,
    onReply: () -> Unit,
    onMessage: (String) -> Unit,
    onActions: () -> Unit,
) {
    val app = LocalApp.current
    val times = LocalTimes.current
    val haptics = LocalHapticFeedback.current
    val still = LocalReduceMotion.current
    val scope = rememberCoroutineScope()
    val older by model.older.collectAsStateWithLifecycle()
    val rows = remember(thread, times) { timeline(thread, times) }
    LaunchedEffect(thread.chat) { app.known[thread.chat.id] = thread.chat }

    val list = rememberLazyListState(initialFirstVisibleItemIndex = Newest)
    val slack = with(LocalDensity.current) { 16.dp.toPx() }
    val atNewest by remember(list) {
        derivedStateOf { list.layoutInfo.visibleItemsInfo.any { it.index == Newest && it.offset > -slack } }
    }

    // Follow new messages only for a reader who rests at the end.
    val newestId = thread.messages.lastOrNull()?.id
    var resting by rememberSaveable { mutableStateOf(true) }
    var seenId by rememberSaveable { mutableStateOf(newestId) }
    var seenAt by rememberSaveable { mutableLongStateOf(thread.messages.lastOrNull()?.ts ?: 0L) }
    var unseen by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(list) {
        var scrolled = false
        snapshotFlow { list.isScrollInProgress to atNewest }.collect { (moving, at) ->
            // A message arriving below also ends "at the newest", but only a scroll means the reader left.
            if (moving) scrolled = true else if (at || scrolled) {
                resting = at
                scrolled = false
            }
            if (at) unseen = false
        }
    }
    LaunchedEffect(newestId) {
        if (newestId == seenId) return@LaunchedEffect
        val newest = thread.messages.lastOrNull()
        // A pending message can also leave the end: cancelled on the phone, or replaced by the sent one.
        val arrived = newest != null && !newest.own && (newest.ts > seenAt || thread.messages.any { it.id == seenId })
        seenId = newestId
        seenAt = newest?.ts ?: 0L
        val pending = newest?.pending == true
        if (resting || pending) {
            if (still) list.scrollToItem(Newest) else list.animateScrollToItem(Newest)
            resting = true
            unseen = false
        } else if (arrived) {
            unseen = true
        }
    }

    val hasMore = thread.hasMore
    LaunchedEffect(hasMore, older, rows.size) {
        if (!hasMore || older != Paging.Idle) return@LaunchedEffect
        snapshotFlow { list.layoutInfo.let { info -> info.totalItemsCount > 0 && (info.visibleItemsInfo.lastOrNull()?.index ?: 0) >= info.totalItemsCount - 3 } }
            .collect { near -> if (near) model.loadOlder() }
    }

    // "Read" means: this message, on a lit screen, in front of the user, and not an old copy.
    val readable = !LocalAmbient.current && LocalScreenIsActive.current &&
        LocalLifecycleOwner.current.lifecycle.currentStateAsState().value == Lifecycle.State.RESUMED
    val shownId = thread.newestDelivered()?.id
    LaunchedEffect(readable, atNewest, shownId, loaded.stale) {
        if (!readable || !atNewest || shownId == null || loaded.stale) return@LaunchedEffect
        delay(ReadAfterMs)
        model.shown(shownId)
    }

    val replyLabel = if (thread.chat.canSend) "Reply" else "Open on phone"
    val replyAction = remember(thread.chat.canSend, onReply) {
        if (thread.chat.canSend) onReply else ({
            app.act("open", "Couldn't open", { app.say("Check your phone") }) { openOnPhone(model.chatId) }
        })
    }
    val retry = remember<(String) -> Unit>(app, model, haptics) {
        { id: String -> if (app.retry(model.chatId, id)) haptics.performHapticFeedback(HapticFeedbackType.Confirm) }
    }
    val scroll = remember(list) { ConversationScroll(list) }
    val titleRoom = 15.dp + with(LocalDensity.current) { 17.sp.toDp() }
    val focus = remember { FocusRequester() }
    ScreenScaffold(
        scrollInfoProvider = scroll,
        timeText = { StatusTimeText(if (offline) "Offline" else null, thread.chat.title.ifBlank { null }, thread.chat.firstName) },
        scrollIndicator = { ScrollIndicator(list, Modifier.align(Alignment.CenterEnd)) },
    ) {
        LazyColumn(
            Modifier.fillMaxSize().semantics {
                testTag = "conversation"
                // The curved title is silent for TalkBack.
                paneTitle = thread.chat.title.ifBlank { "Chat" }
            }
                .requestFocusOnHierarchyActive()
                .rotaryScrollable(RotaryScrollableDefaults.behavior(list), focus, reverseDirection = true),
            state = list,
            // More room at the end: the scroll indicator must not touch the user's own bubbles.
            contentPadding = PaddingValues(start = 10.dp, end = 13.dp, top = titleRoom, bottom = ReplyBarHeight + ReplyBarGap),
            reverseLayout = true,
            verticalArrangement = Arrangement.spacedBy(2.dp, Alignment.Bottom),
        ) {
            item(key = "options") { OptionsRow(list, onActions) }
            items(rows.size, key = { rows[it].key }, contentType = { rows[it]::class }) { index ->
                val row = rows[index]
                val side = if (row !is TimelineRow.Entry) 0 else if (row.message.own) -1 else 1
                val modifier = remember(list, row.key, side) { Modifier.hugCircle(list, row.key, side) }
                when (row) {
                    is TimelineRow.Separator -> TimeSeparator(row.ts, modifier)
                    is TimelineRow.Entry -> MessageRow(row, model.chatId, onMessage, retry, modifier)
                }
            }
            if (hasMore) item(key = "older") { OlderRow(older, model::loadOlder) }
        }
        if (rows.isEmpty()) {
            Text("No messages yet", Modifier.align(Alignment.Center), style = Type.Label, color = Ink.TextSecondary)
        }
        ReplyBar(replyLabel, scroll, replyAction, Modifier.align(Alignment.BottomCenter))
        if (unseen && !atNewest) {
            NewMessagesPill(Modifier.align(Alignment.BottomCenter)) {
                scope.launch { if (still) list.scrollToItem(Newest) else list.animateScrollToItem(Newest) }
            }
        }
    }
}

private const val ReadAfterMs = 700L

private val ReplyBarHeight = 52.dp
private val ReplyBarGap = 6.dp

/**
 * The one main action, along the lower edge of the watch. It slides out of the
 * way with the newest message. As [androidx.wear.compose.material3.EdgeButton],
 * but drawn as a plain shape: that one blends in an offscreen buffer on every
 * frame that scrolls.
 */
@Composable
private fun ReplyBar(label: String, scroll: ConversationScroll, onClick: () -> Unit, modifier: Modifier) {
    val touch = remember { MutableInteractionSource() }
    val pressed by touch.collectIsPressedAsState()
    val accent = LocalPalette.current.accentFill
    val fill = if (pressed) Color.Black.copy(alpha = .25f).compositeOver(accent) else accent
    val screen = LocalConfiguration.current.screenHeightDp.dp
    Box(
        modifier.graphicsLayer { translationY = (size.height + ReplyBarGap.toPx() - scroll.lastItemOffset).coerceIn(0f, size.height * 1.2f) }
            .size(screen * (if (label.length > 8) .74f else .6f), ReplyBarHeight)
            .drawWithCache {
                val radius = screen.toPx() / 2
                val edge = radius - 3.dp.toPx()
                val top = CornerRadius(22.dp.toPx())
                val middle = Offset(size.width / 2, size.height - radius)
                val shape = Path().apply { addRoundRect(RoundRect(0f, 0f, size.width, size.height, topLeftCornerRadius = top, topRightCornerRadius = top)) }
                val glass = Path().apply { addOval(Rect(middle, edge)) }
                val path = Path.combine(PathOperation.Intersect, shape, glass)
                onDrawBehind { drawPath(path, fill) }
            }
            .clickable(touch, indication = null, role = Role.Button, onClick = onClick),
        Alignment.Center,
    ) { Text(label, Modifier.padding(bottom = 4.dp), style = Type.Label, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis) }
}

/** How much room there is under the newest message, whatever lies below it. */
private class ConversationScroll(private val list: LazyListState) : ScrollInfoProvider {
    // The title stays: it says whose chat this is.
    override val isScrollAwayValid = false
    override val isScrollable get() = list.canScrollBackward || list.canScrollForward
    override val isScrollInProgress get() = list.isScrollInProgress
    override val anchorItemOffset = 0f
    override val lastItemOffset: Float
        get() {
            val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == Newest }
                // An empty chat has nothing but the options row, and still needs its reply button.
                ?: return if (list.layoutInfo.totalItemsCount <= Newest) list.layoutInfo.viewportSize.height.toFloat() else 0f
            return (list.layoutInfo.viewportSize.height - list.bottomOf(item)).coerceAtLeast(0f)
        }
}

/** Distance from the top of the screen; the list itself counts from the bottom. */
private fun LazyListState.bottomOf(item: LazyListItemInfo): Float =
    (layoutInfo.viewportSize.height + layoutInfo.viewportStartOffset - item.offset).toFloat()

/**
 * Follows the round edge: a row near the top or bottom moves towards the
 * middle just enough not to lose its corner. [side] is 1 for rows at the
 * start, -1 for rows at the end, 0 for centred ones.
 */
private fun Modifier.hugCircle(list: LazyListState, key: String, side: Int) = graphicsLayer {
    val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key } ?: return@graphicsLayer
    val radius = list.layoutInfo.viewportSize.height / 2f
    if (radius <= 0f) return@graphicsLayer
    val bottom = list.bottomOf(item)
    val middle = bottom - item.size / 2f
    val distance = (abs(middle - radius) / radius).coerceAtMost(1f)
    val inset = radius * (1 - sqrt(1 - distance * distance)) - 10.dp.toPx()
    translationX = side * inset.coerceIn(0f, 30.dp.toPx())
    val edge = ((distance - .72f) / .28f).coerceIn(0f, 1f)
    val shrink = 1f - .08f * edge
    scaleX = shrink
    scaleY = shrink
}

@Composable
private fun TimeSeparator(ts: Long, modifier: Modifier) {
    TimedText(Type.Meta, Ink.TextTertiary, modifier.fillMaxWidth().padding(top = 10.dp, bottom = 3.dp), TextAlign.Center, key = ts) { separator(ts, it) }
}

@Composable
private fun OptionsRow(list: LazyListState, onClick: () -> Unit) {
    fun revealed(): Float {
        val item = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == 0 } ?: return 0f
        return (1f + item.offset.toFloat() / item.size.coerceAtLeast(1)).coerceIn(0f, 1f)
    }
    val enabled by remember(list) { derivedStateOf { revealed() > .6f } }
    Box(Modifier.fillMaxWidth().padding(top = 4.dp).graphicsLayer {
        compositingStrategy = CompositingStrategy.ModulateAlpha
        alpha = revealed()
    }, Alignment.Center) {
        Row(
            Modifier.clip(Radius.Pill).background(Ink.Surface).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
                .heightIn(min = 48.dp).padding(horizontal = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Outlined.MoreHoriz, null, Modifier.size(20.dp), tint = Ink.TextSecondary)
            Spacer(Modifier.width(8.dp))
            Text("Chat options", style = Type.Label, color = Ink.Text)
        }
    }
}

@Composable
private fun OlderRow(older: Paging, onRetry: () -> Unit) {
    // One height for every state, so the messages below never shift.
    Box(Modifier.fillMaxWidth().height(OlderHeight), Alignment.Center) {
        if (older == Paging.Failed) {
            Row(
                Modifier.clip(Radius.Pill).background(Ink.Surface).clickable(role = Role.Button, onClick = onRetry)
                    .heightIn(min = 48.dp).padding(horizontal = 14.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(Icons.Outlined.Refresh, null, Modifier.size(18.dp), tint = Ink.TextSecondary)
                Spacer(Modifier.width(6.dp))
                Text("Try again", style = Type.Label, color = Ink.Text)
            }
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                if (older == Paging.Loading) Spinner(Modifier.size(22.dp).semantics { contentDescription = "Loading older messages" })
                if (rememberSlow(older == Paging.Loading)) Text(WakingPhone, style = Type.Micro, color = Ink.TextSecondary, maxLines = 1)
            }
        }
    }
}

private val OlderHeight: Dp = 52.dp

@Composable
private fun NewMessagesPill(modifier: Modifier, onClick: () -> Unit) {
    Box(modifier.clickable(onClickLabel = "Go to new messages", role = Role.Button, onClick = onClick).heightIn(min = 48.dp).padding(horizontal = 10.dp), Alignment.Center) {
        Row(
            Modifier.clip(Radius.Pill).background(LocalPalette.current.accentFill).padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Outlined.ArrowDownward, null, Modifier.size(15.dp), tint = Color.White)
            Spacer(Modifier.width(5.dp))
            Text("New", style = Type.Meta, color = Color.White)
        }
    }
}
