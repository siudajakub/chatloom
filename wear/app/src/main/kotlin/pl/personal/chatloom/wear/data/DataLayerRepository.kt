// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.Base64
import java.util.UUID
import kotlin.coroutines.ContinuationInterceptor
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import pl.personal.chatloom.wear.surface.drawn

/**
 * The phone's session as seen from the watch. Memory first, then app-private
 * files, then the phone.
 *
 * Two rules hold everywhere. State changes happen under [lock], and an answer
 * is dropped when the content was wiped after its request ([epoch]). Files are
 * touched only on [io], one job after another in the order of the changes.
 */
internal class DataLayerRepository(
    private val transport: PhoneTransport,
    private val store: WatchStore,
    private val scope: CoroutineScope,
    /** Must run one job at a time, in order. */
    private val io: CoroutineDispatcher,
    private val appVersion: String = "",
    private val now: () -> Long = System::currentTimeMillis,
    /** The tile, the complication or both would now draw something else. */
    private val onSnapshot: (tile: Boolean, complication: Boolean) -> Unit = { _, _ -> },
    /** Whether a message is waiting for the phone, and [onPhoneBack] is wanted when it returns. */
    private val onWaiting: (Boolean) -> Unit = {},
) : WatchRepository {
    private class InboxState {
        val flow = MutableStateFlow(Loaded<Inbox>(null))
        val fetching = Mutex()
        var loadingMore: Job? = null
        var loadMoreResult: Outcome<Unit> = Outcome.Ok(Unit)
        /** Entries asked for so far; pages may overlap, so this can be more than the list holds. */
        var offset = 0
        lateinit var refresher: Refresher
    }

    private class ThreadState {
        val flow = MutableStateFlow(Loaded<Thread>(null))
        val fetching = Mutex()
        var cacheRead = false
        lateinit var refresher: Refresher
    }

    private class Fetched<T>(val epoch: Int, val outcome: Outcome<T>)

    /** A media file on its way; without a [target] it stays in memory. */
    private class Incoming(val target: File?, val epoch: Int, val arrived: CompletableDeferred<Outcome<VoiceAudio>>)

    /** Callers come from the main thread; binder calls and JSON must not run there. */
    private val work: CoroutineContext = scope.coroutineContext[ContinuationInterceptor] ?: EmptyCoroutineContext

    private val lock = Any()
    private var epoch = 0
    private var lastSecure: Boolean? = null
    private var reportedSecure: Boolean? = null

    /** The phone's hash of its account. Unknown: ask `hello` before anything else. */
    private var account: String? = null

    /** Counts the changes of [account] that wiped the user's own unsent messages too. */
    private var accounts = 0

    /** The phone's time of the newest list seen, whoever's it was; see [isOld]. */
    private var newest = 0L

    /** Why the phone refuses everything at the moment; shown instead of content until it answers again. */
    private var refused: Failure? = null

    /** `signed_out` answers in a row, although `hello` had just named an account. */
    private var refusals = 0
    private var helloFailure: Failure? = null

    private val linkState = MutableStateFlow(Link.Connecting)
    private val helloState = MutableStateFlow(Hello())
    private val outbox = MutableStateFlow<List<PendingSend>>(emptyList())
    private val inboxes: Map<InboxFilter, InboxState> = InboxFilter.entries.associateWith { filter ->
        InboxState().also { state -> state.refresher = Refresher(scope) { fetchInbox(filter, state) } }
    }
    private val threads = LinkedHashMap<String, ThreadState>(16, 0.75f, true)

    /** Per chat, the one job that sends its messages. */
    private val lanes = HashMap<String, Job>()

    /** On [io]. What [onWaiting] was last told. */
    private var waitingReported: Boolean? = null

    /** Action ids of reminders without a confirmed result, by chat and time. */
    private val reminders = HashMap<Pair<String, Long>, String>()
    private val client = PhoneClient(transport, onLink = ::onLink, onReported = ::onReported)
    private val images = ImageMemory(4 * 1024 * 1024)
    private val imageSlots = Semaphore(2)
    private val imagesOnTheWay = Shared<ByteArray?>()
    private val privateRefs = HashSet<String>()
    private val mediaWaiting = HashMap<String, Incoming>()
    private var helloDone = false
    private val greeting = Refresher(scope) { fetchHello() }
    private val shownFilters = MutableStateFlow<Map<InboxFilter, Int>>(emptyMap())

    /** An answer in the current lock state has shown content, so the published copy may show it too. */
    private var contentAllowed = false
    private val live = LiveUpdates(scope, now, ::subscribe) {
        greeting.kick()
        refreshVisible()
    }

    override val link: StateFlow<Link> = linkState.asStateFlow()
    override val hello: StateFlow<Hello> = helloState.asStateFlow()

    /** The first job on [io]: nothing is written before the old state is read. */
    private val restored = scope.launch(io) {
        val secure = transport.secure
        if (store.filledSecure == true && !secure) {
            store.wipeContent()
            updateSurfaces(null)
        }
        store.filledSecure = secure
        val oldest = now() - KEEP_UNSENT_MS
        val owner = store.account
        val old = store.outbox().filter { send ->
            send.createdAt > oldest && send.state != PendingSend.SENT &&
                (owner == null || send.account == owner) &&
                (send.file == null || File(send.file).exists())
        }.map {
            when {
                it.state != PendingSend.SENDING -> it
                it.left || it.uncertain -> it.copy(state = PendingSend.UNCONFIRMED, uncertain = true)
                else -> it.copy(state = PendingSend.WAITING, settledAt = it.createdAt)
            }
        }
        val hello = store.hello()
        val main = store.inbox(InboxFilter.Main)
        val reported = store.reportedSecure
        val allowed = store.contentAllowed
        val seen = maxOf(store.newest, main?.updatedAt ?: 0)
        synchronized(lock) {
            lastSecure = secure
            reportedSecure = reported
            account = owner
            newest = seen
            outbox.update { old + it }
            if (epoch == 0) {
                contentAllowed = allowed
                hello?.let { helloState.value = it }
                if (main != null) inboxes.getValue(InboxFilter.Main).flow.update {
                    if (it.value == null) Loaded(main, stale = true) else it
                }
            }
        }
        // A job of its own: the first screen waits for this one.
        scope.launch(io) {
            store.deleteVoiceExcept(outbox.value.mapTo(HashSet()) { it.actionId })
            reportWaiting()
        }
        resumeWaiting()
    }

    init {
        // A phone that comes back only matters to an open screen.
        scope.launch {
            live.active.collectLatest {
                if (!it) return@collectLatest
                resumeWaiting()
                transport.phoneChanges().collect { onPhoneChanged() }
            }
        }
    }

    // Inbox

    override fun inbox(filter: InboxFilter): Flow<Loaded<Inbox>> = flow {
        restored.join()
        guardLock()
        val state = inboxes.getValue(filter)
        if (state.flow.value.value == null) {
            val before = synchronized(lock) { epoch }
            val cached = withContext(io) { store.inbox(filter) }
            commit(before) {
                state.flow.update { if (it.value == null && cached != null) Loaded(cached, stale = true) else it }
            }
        }
        live.enter(LiveUpdates.INBOX)
        shownFilters.update { it + (filter to (it[filter] ?: 0) + 1) }
        try {
            if (!helloDone) greeting.ensure()
            state.refresher.kick()
            emitAll(state.flow)
        } finally {
            shownFilters.update {
                val left = (it[filter] ?: 1) - 1
                if (left > 0) it + (filter to left) else it - filter
            }
            live.leave(LiveUpdates.INBOX)
        }
    }.flowOn(work)

    override suspend fun refreshInbox(filter: InboxFilter) {
        restored.join()
        inboxes.getValue(filter).refresher.kick().join()
    }

    /** Asks again for everything the user has already scrolled through, then swaps it in at once. */
    private suspend fun fetchInbox(filter: InboxFilter, state: InboxState) = state.fetching.withLock {
        restored.join()
        val pages = ((state.flow.value.value?.chats?.size ?: 0) + PAGE - 1).div(PAGE).coerceIn(1, MAX_REFRESH_PAGES)
        val collected = LinkedHashMap<String, Chat>()
        var result: Fetched<Inbox>? = null
        // Of the first page: what changes while the others load is then noticed.
        var rev: String? = null
        var offset = 0
        for (page in 0 until pages) {
            val next = inboxPage(filter, offset)
            val value = (next.outcome as? Outcome.Ok)?.value
            if (page == 0) {
                result = next
                rev = value?.rev
            }
            if (value == null || next.epoch != result?.epoch) break
            value.chats.forEach { collected.putIfAbsent(it.id, it) }
            offset += value.chats.size
            result = Fetched(next.epoch, Outcome.Ok(value))
            if (!value.hasMore || value.chats.isEmpty()) break
        }
        val fetched = result ?: return@withLock
        when (val outcome = fetched.outcome) {
            is Outcome.Failed -> commit(fetched.epoch) { state.flow.update { it.copy(stale = true, error = outcome.reason) } }
            is Outcome.Ok -> commit(fetched.epoch) {
                val last = outcome.value
                val old = state.flow.value.value?.chats.orEmpty()
                // Pages that could not be asked for again keep their last known rows.
                val tail = if (last.hasMore) old.drop(offset).filter { it.id !in collected } else emptyList()
                state.offset = offset + tail.size
                if (!contentAllowed) {
                    contentAllowed = true
                    scope.launch(io) { store.contentAllowed = true }
                }
                if (filter == InboxFilter.Main) note(last.updatedAt)
                if (helloState.value.hidden) greeting.kick()
                setInbox(filter, state, last.copy(chats = collected.values + tail, rev = rev, confirmed = collected.size))
            }
        }
    }

    /** An answer may be the first to tell that the phone has changed its account. */
    private fun owned(page: Fetched<Inbox>): Fetched<Inbox> {
        val owner = (page.outcome as? Outcome.Ok)?.value?.account
        val current = synchronized(lock) {
            // An answer from before the last wipe says nothing about today's account.
            if (epoch != page.epoch || !adopt(owner)) return page
            epoch
        }
        greeting.kick()
        refreshVisible()
        return Fetched(current, page.outcome)
    }

    private suspend fun inboxPage(filter: InboxFilter, offset: Int): Fetched<Inbox> {
        val page = owned(
            query("inbox", Inbox.serializer()) {
                put("filter", filter.wire)
                put("offset", offset)
                put("limit", PAGE)
            },
        )
        val value = (page.outcome as? Outcome.Ok)?.value
        if (value?.hidden != true) return page
        hide(value.unread, value.updatedAt.takeIf { it > 0 })
        // Already shown as hidden: there is nothing left to apply.
        return Fetched(NEVER, Outcome.Failed(Failure.ContentHidden))
    }

    /** Under [lock]. */
    private fun setInbox(filter: InboxFilter, state: InboxState, inbox: Inbox, stale: Boolean = false) {
        inbox.chats.forEach { if (it.ephemeral) it.avatar?.let(privateRefs::add) }
        state.flow.value = Loaded(inbox, stale)
        saveInbox(filter, inbox)
    }

    /** Under [lock]. */
    private fun saveInbox(filter: InboxFilter, inbox: Inbox) {
        scope.launch(io) {
            val stored = store.saveInbox(filter, inbox)
            if (filter == InboxFilter.Main) updateSurfaces(stored)
        }
    }

    /** On [io]. Asks a surface to draw only when it would look different, and after a wipe always. */
    private fun updateSurfaces(stored: Inbox?) {
        val before = store.drawn
        val after = drawn(stored)
        if (after == before) return
        onSnapshot(after.tile != before?.tile, after.complication != before?.complication)
        store.drawn = after
    }

    override suspend fun loadMoreInbox(filter: InboxFilter): Outcome<Unit> {
        restored.join()
        val state = inboxes.getValue(filter)
        val job = synchronized(lock) {
            state.loadingMore?.takeIf { it.isActive } ?: scope.launch {
                state.loadMoreResult = state.fetching.withLock { appendPage(filter, state) }
            }.also { state.loadingMore = it }
        }
        job.join()
        return state.loadMoreResult
    }

    private suspend fun appendPage(filter: InboxFilter, state: InboxState): Outcome<Unit> {
        val before = state.flow.value.value ?: return Outcome.Failed(Failure.NotReady)
        if (!before.hasMore) return Outcome.Ok(Unit)
        // A list from the cache or the published snapshot has no offset yet.
        val page = inboxPage(filter, maxOf(state.offset, before.chats.size))
        val value = when (val outcome = page.outcome) {
            is Outcome.Ok -> outcome.value
            is Outcome.Failed -> return outcome
        }
        commit(page.epoch) {
            val current = state.flow.value.value ?: return@commit
            val known = current.chats.mapTo(HashSet()) { it.id }
            state.offset = maxOf(state.offset, before.chats.size) + value.chats.size
            val more = value.hasMore && value.chats.isNotEmpty()
            state.flow.update {
                it.copy(
                    value = current.copy(
                        chats = current.chats + value.chats.filter { c -> known.add(c.id) },
                        hasMore = more,
                        glance = value.glance,
                    ),
                )
            }
        }
        return Outcome.Ok(Unit)
    }

    override suspend fun search(query: String): Outcome<Inbox> {
        restored.join()
        val found = owned(
            query("inbox", Inbox.serializer()) {
                put("filter", "all")
                put("query", query)
                put("offset", 0)
                put("limit", PAGE)
            },
        )
        val value = (found.outcome as? Outcome.Ok)?.value ?: return found.outcome
        if (value.hidden) {
            hide(value.unread)
            return Outcome.Failed(Failure.ContentHidden)
        }
        val current = commit(found.epoch) { value.chats.forEach { if (it.ephemeral) it.avatar?.let(privateRefs::add) } }
        return if (current) found.outcome else Outcome.Failed(Failure.ContentHidden)
    }

    // Thread

    override fun thread(chatId: String): Flow<Loaded<Thread>> = flow {
        restored.join()
        guardLock()
        live.enter(chatId)
        try {
            val state = threadState(chatId)
            readCachedThread(chatId, state)
            if (!helloDone) greeting.ensure()
            state.refresher.kick()
            emitAll(
                combine(state.flow, outbox.map { all -> all.filter { it.chatId == chatId } }.distinctUntilChanged()) { loaded, pending ->
                    shown(chatId, loaded, pending)
                }.distinctUntilChanged(),
            )
        } finally {
            live.leave(chatId)
        }
    }.flowOn(work)

    private fun threadState(chatId: String): ThreadState = synchronized(lock) {
        threads.getOrPut(chatId) {
            ThreadState().also { state -> state.refresher = Refresher(scope) { fetchThread(chatId, state) } }
        }.also {
            val spare = threads.keys.filter { it != chatId && !live.shows(it) }
            spare.take((threads.size - THREADS_IN_MEMORY).coerceAtLeast(0)).forEach(threads::remove)
        }
    }

    private suspend fun readCachedThread(chatId: String, state: ThreadState) {
        if (state.cacheRead) return
        val before = synchronized(lock) { epoch }
        val cached = withContext(io) { store.thread(chatId) }
        commit(before) {
            state.cacheRead = true
            state.flow.update { if (it.value == null && cached != null) Loaded(cached, stale = true) else it }
        }
    }

    private fun shown(chatId: String, loaded: Loaded<Thread>, pending: List<PendingSend>): Loaded<Thread> {
        if (pending.isEmpty() || loaded.error == Failure.ContentHidden) return loaded
        val base = loaded.value ?: Thread(chat(chatId) ?: return loaded)
        val messages = PendingMessages.show(base.messages, pending, base.chat.sendVia, base.chat.route)
        return loaded.copy(value = base.copy(messages = messages))
    }

    private suspend fun fetchThread(chatId: String, state: ThreadState) = state.fetching.withLock {
        val page = messagesPage(chatId, null)
        commit(page.epoch) {
            when (val outcome = page.outcome) {
                is Outcome.Failed -> state.flow.update { it.copy(stale = true, error = outcome.reason) }
                is Outcome.Ok -> {
                    val old = state.flow.value.takeUnless { it.stale && it.error == null }?.value
                    setThread(chatId, state, merged(old, outcome.value))
                    settleSeen(chatId, outcome.value.messages)
                    settleLost(chatId, outcome.value.messages)
                }
            }
        }
        Unit
    }

    /** The newest page replaces what it covers; older pages stay only when they join up with it. */
    private fun merged(old: Thread?, page: Thread): Thread {
        if (old == null || !page.hasMore || (old.cursor == null && old.hasMore)) return page
        val ids = page.messages.mapTo(HashSet()) { it.id }
        val joint = old.messages.indexOfFirst { it.id in ids }
        if (joint <= 0) return page
        return page.copy(messages = old.messages.take(joint) + page.messages, cursor = old.cursor, hasMore = old.hasMore)
    }

    private suspend fun messagesPage(chatId: String, before: String?) = query("messages", Thread.serializer()) {
        put("chatId", chatId)
        before?.let { put("before", it) }
        put("limit", PAGE)
    }

    /** Under [lock]. */
    private fun setThread(chatId: String, state: ThreadState, thread: Thread) {
        keepOffDisk(thread)
        state.flow.value = Loaded(thread)
        scope.launch(io) { store.saveThread(chatId, thread) }
    }

    /** Under [lock]. */
    private fun keepOffDisk(thread: Thread) {
        if (!thread.chat.ephemeral) return
        thread.chat.avatar?.let(privateRefs::add)
        thread.messages.forEach { message -> message.media?.ref?.let(privateRefs::add) }
    }

    override suspend fun loadOlder(chatId: String): Outcome<Unit> {
        restored.join()
        val state = threadState(chatId)
        val asked = state.flow.value.value?.cursor
        return state.fetching.withLock {
            val now = state.flow.value.value ?: return Outcome.Failed(Failure.NotReady)
            // A call that waited for another one has got its page already.
            if (!now.hasMore || now.cursor != asked) return Outcome.Ok(Unit)
            // A cached thread has no usable cursor before its first refresh.
            val cursor = now.cursor ?: return Outcome.Failed(Failure.NotReady)
            val page = messagesPage(chatId, cursor)
            val older = when (val outcome = page.outcome) {
                is Outcome.Ok -> outcome.value
                is Outcome.Failed -> return outcome
            }
            commit(page.epoch) {
                val current = state.flow.value.value ?: return@commit
                keepOffDisk(older)
                val known = current.messages.mapTo(HashSet()) { it.id }
                val added = older.messages.filterNot { it.id in known }
                state.flow.update {
                    it.copy(
                        value = current.copy(
                            messages = added + current.messages,
                            cursor = older.cursor,
                            hasMore = older.hasMore && older.cursor != null,
                        ),
                    )
                }
            }
            Outcome.Ok(Unit)
        }
    }

    // Sending

    override suspend fun sendText(chatId: String, text: String, replyTo: String?, route: String?): Outcome<Unit> {
        if (text.isBlank()) return Outcome.Failed(Failure.Internal)
        val target = replyTo?.takeUnless { it.isLocal() }
        val way = if (target == null) wayTo(chatId, route) else null
        return enqueue {
            val quoted = target?.let { id -> loadedMessages(chatId).firstOrNull { it.id == id } }
            PendingSend(
                actionId = UUID.randomUUID().toString(),
                chatId = chatId,
                createdAt = now(),
                text = text,
                replyTo = target,
                quote = quoted?.let { Quote(it.sender, it.text.take(QUOTE_CHARS)) },
                network = quoted?.network ?: way?.network,
                route = way?.route,
                ephemeral = isEphemeral(chatId),
            )
        }
    }

    override suspend fun sendVoice(chatId: String, recording: Recording, replyTo: String?, route: String?): Outcome<Unit> {
        val target = replyTo?.takeUnless { it.isLocal() }
        val way = if (target == null) wayTo(chatId, route) else null
        val step = if (recording.waveform.size <= 100) 1 else (recording.waveform.size + 99) / 100
        return enqueue(recording.file) {
            val actionId = UUID.randomUUID().toString()
            val quoted = target?.let { id -> loadedMessages(chatId).firstOrNull { it.id == id } }
            PendingSend(
                actionId = actionId,
                chatId = chatId,
                createdAt = now(),
                kind = "voice",
                replyTo = target,
                quote = quoted?.let { Quote(it.sender, it.text.take(QUOTE_CHARS)) },
                network = quoted?.network ?: way?.network,
                route = way?.route,
                file = store.voiceFile(actionId).path,
                durationMs = recording.durationMs,
                waveform = recording.waveform.chunked(step) { it.max().coerceIn(0, 1024) },
                ephemeral = isEphemeral(chatId),
            )
        }
    }

    private class Way(val route: String, val network: String?)

    /** Where a new message goes: to [route], or where the chat would send it at this moment. */
    private fun wayTo(chatId: String, route: String?): Way? {
        val chat = chat(chatId)
        val to = route ?: chat?.route ?: return null
        return Way(to, chat?.takeIf { it.route == to }?.sendVia)
    }

    /**
     * Stores the send, then shows it, then lets it go. In [scope]: a screen that
     * closes meanwhile must not leave a message stored but never sent.
     */
    private suspend fun enqueue(recording: File? = null, make: () -> PendingSend): Outcome<Unit> {
        val before = synchronized(lock) { accounts }
        return scope.async(io) {
            restored.join()
            // Written for an account that has gone since. Checked before anything is
            // stored: its wipe is over then, and would not find this any more.
            val owner = synchronized(lock) { if (accounts == before) Outcome.Ok(account) else null }
                ?: return@async Outcome.Failed(Failure.Internal)
            val send = make().copy(account = owner.value)
            val stored = (recording == null || store.keepVoice(send.actionId, recording)) &&
                store.saveOutbox(outbox.value + send)
            val accepted = stored && synchronized(lock) {
                // Gone only now: the wipe comes after this job and takes the stored copy.
                (accounts == before).also {
                    if (it) {
                        // The account may have become known while the files were written.
                        outbox.update { all -> all + send.copy(account = send.account ?: account) }
                        drive(chatId = send.chatId)
                    }
                }
            }
            if (accepted) {
                recording?.delete()
                Outcome.Ok(Unit)
            } else {
                if (recording != null) store.voiceFile(send.actionId).delete()
                Outcome.Failed(Failure.Internal)
            }
        }.await()
    }

    /** Under [lock]. A running lane finds new messages by itself. */
    private fun drive(chatId: String) {
        if (chatId in lanes) return
        val lane = scope.launch(start = CoroutineStart.LAZY) { runLane(chatId) }
        lanes[chatId] = lane
        // Usually it has gone by then; one that broke must not block its chat.
        lane.invokeOnCompletion { synchronized(lock) { lanes.remove(chatId, lane) } }
        lane.start()
    }

    /**
     * One send per chat at a time, so messages arrive in the order they were
     * written. The first that does not reach the phone makes the rest wait, too.
     */
    private suspend fun runLane(chatId: String) {
        val me = currentCoroutineContext()[Job]
        while (true) {
            val next = synchronized(lock) {
                // Another account has taken over.
                if (lanes[chatId] !== me) return
                giveUpWaiting()
                outbox.value.firstOrNull { it.chatId == chatId && it.state in UNDER_WAY }
                    ?: run { lanes -= chatId; return }
            }
            val outcome = attempt(next)
            settle(next.actionId, outcome)
            if ((outcome as? Outcome.Failed)?.reason !in NOT_REACHED) continue
            synchronized(lock) {
                if (lanes[chatId] !== me) return
                outbox.value.filter { it.chatId == chatId && it.state == PendingSend.SENDING }.forEach { send ->
                    editSend(send.actionId) { it.copy(state = PendingSend.WAITING, settledAt = now()) }
                }
                lanes -= chatId
            }
            return
        }
    }

    /** Under [lock]. After a day nobody expects a message to leave by itself any more. */
    private fun giveUpWaiting() {
        outbox.value.filter { it.state == PendingSend.WAITING && now() - it.settledAt > WAIT_MS }
            .forEach { send -> editSend(send.actionId) { it.copy(state = PendingSend.FAILED) } }
    }

    /** Tries whatever has never left the watch. Without a phone this costs one question to Play services. */
    private fun resumeWaiting() = synchronized(lock) {
        giveUpWaiting()
        outbox.value.filter { it.state == PendingSend.WAITING }.mapTo(LinkedHashSet()) { it.chatId }.forEach(::drive)
    }

    /**
     * The phone is within reach again, perhaps with the app closed. Returns
     * when everything has been tried and the results are stored: at once when
     * nothing waits, and after [PHONE_BACK_MS] in any case. What is still under
     * way then goes on for as long as the system lets it.
     */
    suspend fun onPhoneBack() {
        withTimeoutOrNull(PHONE_BACK_MS) {
            restored.join()
            val running = synchronized(lock) {
                resumeWaiting()
                lanes.values.toList()
            }
            running.joinAll()
            settleDisk()
        }
    }

    private fun onLink(link: Link) {
        // Only when it comes back, not with every answer: the phone may be there
        // and still not ready, and its answer must not start the next question.
        val back = link == Link.Connected && linkState.value != Link.Connected
        linkState.value = link
        if (back) resumeWaiting()
    }

    private suspend fun attempt(send: PendingSend): Outcome<JsonObject> {
        // It may have been written long ago: first ask whose account the phone has now.
        if (synchronized(lock) { !helloDone }) {
            greeting.ensure().join()
            val failure = synchronized(lock) { helloFailure.takeUnless { helloDone } }
            if (failure != null) return if (failure in REFUSALS) Outcome.Failed(failure) else NOT_SENT
        }
        val sender = when (val known = knownAccount()) {
            is Outcome.Ok -> known.value
            is Outcome.Failed -> return if (known.reason in REFUSALS) known else NOT_SENT
        }
        // Wiped together with its account, or written for another one.
        if (outbox.value.none { it.actionId == send.actionId && it.account == sender }) return NOT_SENT
        val file = send.file?.let(::File)
        if (file != null && !file.exists()) return Outcome.Failed(Failure.NotFound)
        var tries = 0
        while (true) {
            val outcome = call(send, sender, file)
            // The phone app is still starting and has done nothing with it.
            if ((outcome as? Outcome.Failed)?.reason != Failure.NotReady || tries++ == 2) return outcome
            delay(SEND_AGAIN_MS)
        }
    }

    private suspend fun call(send: PendingSend, sender: String, file: File?): Outcome<JsonObject> =
        client.call(
            method = if (file == null) "sendText" else "sendVoice",
            // Derived, so that an answer can still be matched after a timeout or a restart.
            id = SEND_PREFIX + send.actionId,
            timeoutMs = if (file == null) PhoneClient.TIMEOUT_MS else SLOW_MS,
            prepare = { node ->
                (
                    file == null ||
                        withTimeoutOrNull(SLOW_MS) { transport.sendFile(node, Paths.VOICE + send.actionId, file) } == true
                    ) && markLeft(send.actionId)
            },
        ) {
            put("account", sender)
            put("chatId", send.chatId)
            put("actionId", send.actionId)
            send.replyTo?.let { put("replyTo", it) }
            send.route?.let { put("route", it) }
            if (file == null) {
                put("text", send.text)
            } else {
                put("durationMs", send.durationMs)
                putJsonArray("waveform") { send.waveform.forEach { add(it) } }
            }
        }

    /** From here on a killed process cannot know whether the message arrived. False: do not send it. */
    private suspend fun markLeft(actionId: String): Boolean {
        val stored = synchronized(lock) {
            if (outbox.value.none { it.actionId == actionId }) return false
            editSend(actionId) { it.copy(state = PendingSend.SENDING, left = true) }
        }
        // Its account may have gone while the file was written.
        return stored.await() && outbox.value.any { it.actionId == actionId }
    }

    private fun settle(actionId: String, outcome: Outcome<JsonObject>) {
        val failure = (outcome as? Outcome.Failed)?.reason
        var wiped = false
        val chatId = synchronized(lock) {
            val send = outbox.value.firstOrNull { it.actionId == actionId } ?: return
            if (send.state == PendingSend.SENT) return
            // The send is still here, so the refusal is about the account it was written for.
            if (failure == Failure.SignedOut) {
                wiped = true
                return@synchronized send.chatId
            }
            if ((outcome as? Outcome.Ok)?.value?.string("state") == "cancelled") {
                drop(setOf(actionId))
                return@synchronized send.chatId
            }
            // The recording does not fit the network, whoever asks and however often.
            val refused = send.kind == "voice" && failure == Failure.Unsupported
            val state = when (outcome) {
                is Outcome.Ok -> when (outcome.value.string("state")) {
                    "sent" -> PendingSend.SENT
                    "queued" -> PendingSend.QUEUED
                    "failed" -> PendingSend.FAILED
                    else -> PendingSend.UNCONFIRMED
                }
                is Outcome.Failed -> when {
                    refused -> PendingSend.FAILED
                    outcome.reason in UNCERTAIN || send.uncertain -> PendingSend.UNCONFIRMED
                    outcome.reason in NOT_REACHED -> PendingSend.WAITING
                    else -> PendingSend.FAILED
                }
            }
            // Tried once more in vain: it has been waiting since the first time.
            val since = if (state == PendingSend.WAITING && send.settledAt > 0) send.settledAt else now()
            editSend(actionId) {
                it.copy(
                    state = state,
                    uncertain = state == PendingSend.UNCONFIRMED,
                    left = false,
                    refused = refused,
                    settledAt = since,
                    file = it.file.takeUnless { state == PendingSend.SENT },
                )
            }
            if (state == PendingSend.SENT) scope.launch(io) { store.voiceFile(actionId).delete() }
            threads[send.chatId]?.let { thread ->
                // The one reason the user has to act on elsewhere; the message itself only says "failed".
                if (failure == Failure.NeedsReview) thread.flow.update { it.copy(error = failure) }
                settleSeen(send.chatId, thread.flow.value.value?.messages.orEmpty())
            }
            send.chatId
        }
        if (wiped) return signedOut(null)
        if (failure == Failure.ContentHidden) hide(null)
        if (failure == Failure.Disabled) disabled()
        if (failure == null) {
            accepted()
            if (live.shows(chatId)) threadState(chatId).refresher.kick()
            refreshShownInboxes()
        }
    }

    /** Under [lock]. Drops sends that the phone now shows as its own message. */
    private fun settleSeen(chatId: String, messages: List<Message>) {
        val mine = outbox.value.filter { it.chatId == chatId }
        if (mine.isEmpty()) return
        val found = PendingMessages.match(messages, mine)
        val time = now()
        val done = mine.filter { send ->
            val real = found[send.actionId]
            if (real != null) real.status == "sent" || real.status == "read"
            // Confirmed by an answer, but not on this page (deleted at once, already far up).
            else send.state == PendingSend.SENT && time - send.settledAt > UNSEEN_MS
        }.mapTo(HashSet()) { it.actionId }
        if (done.isNotEmpty()) drop(done)
    }

    /**
     * Under [lock], for a page fresh from the phone. A send the phone was still
     * working on is not there any more: only a retry with its action id can tell
     * what became of it.
     */
    private fun settleLost(chatId: String, messages: List<Message>) {
        val queued = outbox.value.filter {
            it.chatId == chatId && it.state == PendingSend.QUEUED && now() - it.settledAt > UNSEEN_MS
        }
        val found = PendingMessages.match(messages, queued)
        queued.filter { it.actionId !in found }.forEach { send ->
            editSend(send.actionId) { it.copy(state = PendingSend.UNCONFIRMED, uncertain = true) }
        }
    }

    /** Under [lock]. */
    private fun drop(actionIds: Set<String>) {
        outbox.update { all -> all.filterNot { it.actionId in actionIds } }
        scope.launch(io) {
            actionIds.forEach { store.voiceFile(it).delete() }
            saveOutbox()
        }
    }

    /** On [io]. */
    private fun saveOutbox(): Boolean = store.saveOutbox(outbox.value).also { reportWaiting() }

    /**
     * On [io]. Someone has to listen for the phone while a message waits, and
     * nobody otherwise. Not taken back while one is on its way, because the
     * listener may be what carries it.
     */
    private fun reportWaiting() {
        val states = outbox.value.mapTo(HashSet()) { it.state }
        val waiting = PendingSend.WAITING in states ||
            (waitingReported != false && PendingSend.SENDING in states)
        if (waiting == waitingReported) return
        waitingReported = waiting
        onWaiting(waiting)
        // The phone may have come back just before anyone listened.
        if (waiting) scope.launch {
            delay(LOOK_AGAIN_MS)
            resumeWaiting()
        }
    }

    /** Under [lock]. */
    private fun editSend(actionId: String, edit: (PendingSend) -> PendingSend): Deferred<Boolean> {
        outbox.update { all -> all.map { if (it.actionId == actionId) edit(it) else it } }
        return scope.async(io) { saveOutbox() }
    }

    override fun retry(chatId: String, messageId: String) {
        val actionId = messageId.removePrefix(PendingSend.LOCAL_PREFIX)
        synchronized(lock) {
            val send = outbox.value.firstOrNull { it.actionId == actionId && it.chatId == chatId } ?: return
            // A send that is under way or done must not start twice.
            if (send.state == PendingSend.SENDING || send.state == PendingSend.SENT || send.refused) return
            if (send.state != PendingSend.WAITING) {
                editSend(actionId) { it.copy(state = PendingSend.SENDING, left = false, settledAt = 0) }
            }
            drive(chatId)
        }
    }

    // Actions

    override suspend fun react(chatId: String, messageId: String, key: String, remove: Boolean): Outcome<Unit> {
        if (messageId.isLocal()) return Outcome.Failed(Failure.NotAllowed)
        return act("react", chatId, refreshThread = true) {
            put("messageId", messageId)
            put("key", key)
            put("remove", remove)
            put("actionId", UUID.randomUUID().toString())
        }
    }

    override suspend fun vote(chatId: String, messageId: String, optionIds: List<String>): Outcome<Unit> =
        act("vote", chatId, refreshThread = true) {
            put("messageId", messageId)
            putJsonArray("optionIds") { optionIds.forEach { add(it) } }
            put("actionId", UUID.randomUUID().toString())
        }

    override suspend fun markRead(chatId: String, messageId: String?): Outcome<Unit> {
        // An absent id is the explicit "Mark as read", which sends more than a
        // "shown" does; a local message must not turn one into the other.
        val shown = if (messageId?.isLocal() == true) {
            loadedMessages(chatId).lastOrNull()?.id ?: return Outcome.Ok(Unit)
        } else {
            messageId
        }
        return act("markRead", chatId, edit = { it.copy(unread = 0, markedUnread = false) }) {
            shown?.let { put("messageId", it) }
        }
    }

    override suspend fun markUnread(chatId: String) =
        act("markUnread", chatId, edit = { it.copy(markedUnread = true) }) {}

    override suspend fun mute(chatId: String, muted: Boolean, until: Long?) =
        act("mute", chatId, edit = { it.copy(muted = muted) }) {
            put("muted", muted)
            until?.let { put("until", it) }
        }

    override suspend fun pin(chatId: String, value: Boolean) =
        act("pin", chatId, edit = { it.copy(pinned = value) }) { put("value", value) }

    override suspend fun archive(chatId: String, value: Boolean) = act("archive", chatId) { put("value", value) }

    override suspend fun remind(chatId: String, dueAt: Long): Outcome<Unit> {
        // Kept until the phone confirms it, also when this screen stops waiting:
        // the same reminder picked again must not become a second one.
        val actionId = synchronized(lock) {
            reminders.keys.removeAll { (_, due) -> due < now() }
            reminders.getOrPut(chatId to dueAt) { UUID.randomUUID().toString() }
        }
        val outcome = act("remind", chatId) {
            put("dueAt", dueAt)
            put("actionId", actionId)
        }
        if (outcome is Outcome.Ok) synchronized(lock) { reminders.remove(chatId to dueAt, actionId) }
        return outcome
    }

    private suspend fun act(
        method: String,
        chatId: String,
        refreshThread: Boolean = false,
        edit: ((Chat) -> Chat)? = null,
        params: JsonObjectBuilder.() -> Unit,
    ): Outcome<Unit> {
        restored.join()
        val fetched = query(method, JsonObject.serializer(), retryNotReady = false) {
            put("chatId", chatId)
            params()
        }
        if (fetched.outcome is Outcome.Failed) return fetched.outcome
        if (edit != null) commit(fetched.epoch) { editChat(chatId, edit) }
        if (!refreshThread) refreshShownInboxes() else if (live.shows(chatId)) threadState(chatId).refresher.kick()
        return Outcome.Ok(Unit)
    }

    /** Under [lock]. The phone's own event follows; this only avoids showing the old state until then. */
    private fun editChat(chatId: String, edit: (Chat) -> Chat) {
        inboxes.forEach { (filter, state) ->
            val inbox = state.flow.value.value ?: return@forEach
            if (inbox.chats.none { it.id == chatId }) return@forEach
            val chats = inbox.chats.map { if (it.id == chatId) edit(it) else it }
            state.flow.update { it.copy(value = inbox.copy(chats = chats)) }
            saveInbox(filter, inbox.copy(chats = chats))
        }
        threads[chatId]?.flow?.update { loaded ->
            loaded.copy(value = loaded.value?.let { it.copy(chat = edit(it.chat)) })
        }
    }

    override suspend fun transcribe(chatId: String, messageId: String): Outcome<Transcript> {
        restored.join()
        if (messageId.isLocal()) return Outcome.Failed(Failure.NotAllowed)
        val fetched = query("transcribe", TranscriptAnswer.serializer(), retryNotReady = false, timeoutMs = TRANSCRIBE_MS) {
            put("chatId", chatId)
            put("messageId", messageId)
        }
        val transcript = when (val outcome = fetched.outcome) {
            is Outcome.Ok -> outcome.value.transcript
            is Outcome.Failed -> return outcome
        }
        val current = commit(fetched.epoch) {
            val state = threads[chatId] ?: return@commit
            val thread = state.flow.value.value ?: return@commit
            val messages = thread.messages.map { if (it.id == messageId) it.copy(transcript = transcript) else it }
            state.flow.update { it.copy(value = thread.copy(messages = messages)) }
        }
        return if (current) Outcome.Ok(transcript) else Outcome.Failed(Failure.ContentHidden)
    }

    @kotlinx.serialization.Serializable
    private data class TranscriptAnswer(val transcript: Transcript = Transcript())

    override suspend fun suggest(chatId: String, replyTo: String?, avoid: List<String>): Outcome<List<String>> {
        restored.join()
        val fetched = query("suggest", SuggestAnswer.serializer(), retryNotReady = false) {
            put("chatId", chatId)
            replyTo?.takeUnless { it.isLocal() }?.let { put("replyTo", it) }
            if (avoid.isNotEmpty()) putJsonArray("avoid") { avoid.forEach { add(it) } }
        }
        val texts = when (val outcome = fetched.outcome) {
            is Outcome.Ok -> outcome.value.suggestions.map { it.trim() }
                .filter { it.isNotEmpty() && it.length <= SUGGESTION_CHARS }.distinct().take(SUGGESTIONS)
            is Outcome.Failed -> return outcome
        }
        return when {
            !commit(fetched.epoch) { } -> Outcome.Failed(Failure.ContentHidden)
            texts.isEmpty() -> Outcome.Failed(Failure.Internal)
            else -> Outcome.Ok(texts)
        }
    }

    @kotlinx.serialization.Serializable
    private data class SuggestAnswer(val suggestions: List<String> = emptyList())

    // Images and files

    override suspend fun image(ref: String, px: Int): ByteArray? = withContext(work) { findImage(ref, px) }

    private suspend fun findImage(ref: String, px: Int): ByteArray? {
        restored.join()
        guardLock()
        val size = px.coerceIn(1, 480)
        val key = "$size $ref"
        images[key]?.let { return it }
        val before = synchronized(lock) { epoch }
        // What was asked for before a wipe is no answer to a question after it.
        return imagesOnTheWay.run("$before $key") { loadImage(ref, size, key, before) }
    }

    private suspend fun loadImage(ref: String, size: Int, key: String, before: Int): ByteArray? {
        images[key]?.let { return it }
        withContext(io) { store.image(ref, size) }?.let { stored ->
            return if (commit(before) { images[key] = stored }) stored else null
        }
        return imageSlots.withPermit {
            if (images.missing(key, now())) return null
            val fetched = query("image", ImageAnswer.serializer(), retryNotReady = false) {
                put("ref", ref)
                put("px", size)
            }
            val bytes = when (val outcome = fetched.outcome) {
                is Outcome.Failed -> {
                    if (outcome.reason in GONE) images.setMissing(key, now())
                    return null
                }
                is Outcome.Ok -> try {
                    Base64.getDecoder().decode(outcome.value.data).takeIf { it.isNotEmpty() }
                } catch (_: IllegalArgumentException) {
                    null
                }
            } ?: return null
            var current = false
            commit(fetched.epoch) {
                current = true
                images[key] = bytes
                if (ref !in privateRefs) {
                    val onTile = tileShows(ref)
                    scope.launch(io) {
                        // So far the tile has drawn an initial.
                        val first = onTile && !store.hasImage(ref)
                        store.saveImage(ref, size, bytes)
                        if (first) onSnapshot(true, false)
                    }
                }
            }
            bytes.takeIf { current }
        }
    }

    private fun tileShows(avatar: String): Boolean {
        val inbox = inboxes.getValue(InboxFilter.Main).flow.value.value?.stored() ?: return false
        return !inbox.hidden && inbox.glance && inbox.recentChats().any { it.avatar == avatar }
    }

    @kotlinx.serialization.Serializable
    private data class ImageAnswer(val data: String = "")

    override suspend fun voiceAudio(chatId: String, messageId: String): Outcome<VoiceAudio> =
        withContext(work) { findAudio(chatId, messageId) }

    private suspend fun findAudio(chatId: String, messageId: String): Outcome<VoiceAudio> {
        restored.join()
        guardLock()
        val private = isEphemeral(chatId)
        if (messageId.isLocal()) {
            val own = store.voiceFile(messageId.removePrefix(PendingSend.LOCAL_PREFIX))
            return withContext(io) { if (private) inMemory(own) else stored(own) }
        }
        val target = if (private) null else store.mediaFile(chatId, messageId)
        if (target != null && withContext(io) { target.exists() }) return Outcome.Ok(VoiceAudio.Stored(target))

        val requestId = UUID.randomUUID().toString()
        val arrived = CompletableDeferred<Outcome<VoiceAudio>>()
        val before = synchronized(lock) {
            mediaWaiting[requestId] = Incoming(target, epoch, arrived)
            epoch
        }
        try {
            val fetched = query("media", JsonObject.serializer(), retryNotReady = false, timeoutMs = SLOW_MS, id = requestId) {
                put("chatId", chatId)
                put("messageId", messageId)
            }
            if (fetched.outcome is Outcome.Failed) return fetched.outcome
            val audio = withTimeoutOrNull(SLOW_MS) { arrived.await() } ?: Outcome.Failed(Failure.Timeout)
            guardLock()
            if (synchronized(lock) { epoch } != before) return Outcome.Failed(Failure.ContentHidden)
            if (target != null) scope.launch(io) { store.trimMedia() }
            return audio
        } finally {
            synchronized(lock) { mediaWaiting.remove(requestId) }
        }
    }

    private fun stored(file: File): Outcome<VoiceAudio> =
        if (file.exists()) Outcome.Ok(VoiceAudio.Stored(file)) else Outcome.Failed(Failure.NotFound)

    private fun inMemory(file: File): Outcome<VoiceAudio> = try {
        if (file.length() > MEMORY_AUDIO_BYTES) Outcome.Failed(Failure.TooLarge)
        else Outcome.Ok(VoiceAudio.InMemory(file.readBytes()))
    } catch (_: IOException) {
        Outcome.Failed(Failure.NotFound)
    }

    /** Reads the file of [requestId] to where it belongs; null when nobody asked for it. Blocking. */
    fun mediaReader(requestId: String): ((InputStream) -> Outcome<VoiceAudio>)? {
        val incoming = synchronized(lock) { mediaWaiting[requestId] } ?: return null
        val target = incoming.target
        return { input ->
            val audio = if (target == null) {
                ChannelFile.readBytes(input, MEMORY_AUDIO_BYTES)?.let { Outcome.Ok(VoiceAudio.InMemory(it)) }
                    ?: Outcome.Failed(Failure.TooLarge)
            } else {
                ChannelFile.read(input, target)
                Outcome.Ok(VoiceAudio.Stored(target))
            }
            // Checked here and not by the caller, who may have stopped waiting. A
            // wipe from now on finds the file by itself.
            guardLock()
            if (synchronized(lock) { epoch } == incoming.epoch) {
                audio
            } else {
                target?.delete()
                Outcome.Failed(Failure.ContentHidden)
            }
        }
    }

    /** [audio] is null when the transfer broke. */
    fun onMediaReceived(requestId: String, audio: Outcome<VoiceAudio>?) {
        synchronized(lock) { mediaWaiting[requestId] }?.arrived?.complete(audio ?: Outcome.Failed(Failure.Timeout))
    }

    override suspend fun openOnPhone(chatId: String?): Outcome<Unit> = withContext(work) {
        restored.join()
        when (val phone = transport.findPhone()) {
            is Phone.Found -> {
                val link = chatId?.let(::chat)?.link ?: APP_LINK
                if (transport.openLink(phone.nodeId, link)) Outcome.Ok(Unit) else Outcome.Failed(Failure.PhoneUnreachable)
            }
            Phone.NoApp -> Outcome.Failed(Failure.NoPhoneApp)
            Phone.Unreachable -> Outcome.Failed(Failure.PhoneUnreachable)
        }
    }

    // What the phone sends on its own

    /** Returns when the message has been dealt with, files included: the process may be frozen right after. */
    suspend fun onMessage(nodeId: String, path: String, body: ByteArray) {
        restored.join()
        // Any wake-up may be the first in a long time.
        synchronized(lock) { giveUpWaiting() }
        when (path) {
            Paths.RESPONSE -> client.onResponse(nodeId, body)?.let { late ->
                if (late.id.startsWith(SEND_PREFIX)) settle(late.id.removePrefix(SEND_PREFIX), client.outcome(late))
            }
            Paths.EVENT -> {
                val event = Frame.unwrap(body)?.let {
                    runCatching { WireJson.decodeFromString(Event.serializer(), it) }.getOrNull()
                } ?: return
                onLink(Link.Connected)
                refreshShownInboxes()
                val chatId = event.chatId
                if (event.type == "chat" && chatId != null && live.shows(chatId)) threadState(chatId).refresher.kick()
            }
        }
        settleDisk()
    }

    @kotlinx.serialization.Serializable
    private data class Event(val type: String = "", val chatId: String? = null)

    /** The phone's published first page. It may be old: Play services deliver it whenever the watch connects. */
    suspend fun onPublishedInbox(body: ByteArray) {
        restored.join()
        guardLock()
        // What the phone publishes depends on a lock state it does not know yet.
        if (synchronized(lock) { reportedSecure } != transport.secure) greeting.ensure()
        val refusing = synchronized(lock) { refused != null }
        // The account or the switch may have changed: only an answer clears the refusal.
        if (refusing) refreshVisible()
        val inbox = Frame.unwrap(body)?.let {
            runCatching { WireJson.decodeFromString(Inbox.serializer(), it) }.getOrNull()
        } ?: return
        val secure = transport.secure
        synchronized(lock) {
            if (isOld(inbox)) return@synchronized
            take(inbox, refusing, secure)
            newest = inbox.updatedAt
            keepNewest()
        }
        // Delivered: the phone was within reach just now.
        resumeWaiting()
        settleDisk()
    }

    /**
     * Under [lock]. The phone's times never go back, so an older list was only
     * delivered late, and may be of an account that has gone since. A mark far
     * ahead comes from a clock that was wrong and must not shut out the lists
     * that follow.
     */
    private fun isOld(inbox: Inbox) = inbox.updatedAt < newest && newest <= now() + AHEAD_MS

    /** Under [lock]. [updatedAt] of an answer. Stored only with a wipe or a published list, not for every refresh. */
    private fun note(updatedAt: Long) {
        if (updatedAt > newest || newest > now() + AHEAD_MS) newest = updatedAt
    }

    /** Under [lock]. */
    private fun keepNewest() {
        val time = newest
        scope.launch(io) { store.newest = time }
    }

    /** Under [lock], so that nothing newer gets in between. */
    private fun take(inbox: Inbox, refusing: Boolean, secure: Boolean) {
        val state = inboxes.getValue(InboxFilter.Main)
        if (inbox.signedOut) {
            if (account != null || refused != Failure.SignedOut) nobodySignedIn()
            return
        }
        if (inbox.hidden) {
            // A phone that refuses publishes an empty, hidden list as well.
            if (!refusing) {
                if (adopt(inbox.account) && watched()) greeting.kick()
                hide(inbox.unread, inbox.updatedAt)
                // Hidden here can also mean "not on the watch face": the screens ask for themselves.
                refreshVisible()
            }
            return
        }
        if (inbox.account == null && account != null) {
            // Nobody knows whose rows these are: the phone's answers do. The next screen asks by itself.
            if (watched()) {
                greeting.ensure()
                state.refresher.kick()
            }
            return
        }
        val changed = adopt(inbox.account)
        if (changed && watched()) {
            greeting.kick()
            refreshVisible()
        }
        if (!secure && !contentAllowed) {
            // Possibly published while the watch still had a lock: ask instead. Not
            // waited for: the answer arrives on the thread this may be running on.
            state.refresher.kick()
        } else if (InboxFilter.Main in shownFilters.value && !changed) {
            // Usually the event about the same change has fetched it already.
            if (!state.flow.value.covers(inbox)) state.refresher.kick()
        } else {
            val old = state.flow.value.value?.takeIf { it.account == inbox.account }?.chats.orEmpty()
            val known = old.associateBy { it.id }
            // Previews of disappearing chats are left out of the published copy only.
            val first = inbox.chats.map { new -> known[new.id]?.takeIf { new.ephemeral && it.ts == new.ts } ?: new }
            val rest = if (inbox.hasMore) beyond(first, old) else emptyList()
            state.offset = 0
            setInbox(InboxFilter.Main, state, inbox.copy(chats = first + rest, confirmed = first.size), stale = true)
        }
    }

    /**
     * The rows of [old] that follow [page] in the phone's order, pinned chats
     * first. One that belongs between its rows and is not there is gone.
     */
    private fun beyond(page: List<Chat>, old: List<Chat>): List<Chat> {
        val last = page.lastOrNull() ?: return old
        val oldest = page.filter { it.pinned == last.pinned }.minOf { it.ts }
        val ids = page.mapTo(HashSet()) { it.id }
        return old.filter { it.id !in ids && if (it.pinned == last.pinned) it.ts < oldest else last.pinned }
    }

    fun onPhoneChanged() {
        resumeWaiting()
        live.wake()
        if (synchronized(lock) { refused != null }) refreshVisible()
    }

    /** Whether the list shown is fresh and has everything the [published] one tells. */
    private fun Loaded<Inbox>.covers(published: Inbox): Boolean {
        val shown = value ?: return false
        // Play services store the published list, so it leaves out these previews.
        fun Chat.asPublished() = if (ephemeral) copy(preview = "", previewSender = null) else this
        return !stale && error == null && shown.unread == published.unread && shown.glance == published.glance &&
            shown.chats.size >= published.chats.size &&
            published.chats.indices.all { shown.chats[it].asPublished() == published.chats[it].asPublished() }
    }

    /** Whether any screen shows content. Without one, whatever is missing is fetched when one opens. */
    private fun watched() = shownFilters.value.isNotEmpty() || live.chats().isNotEmpty()

    private suspend fun settleDisk() = withContext(io) { }

    // Shared

    private suspend fun subscribe(chatId: String?): LiveUpdates.Answer {
        restored.join()
        val outcome = query("subscribe", JsonObject.serializer(), retryNotReady = false) {
            chatId?.let { put("chatId", it) }
        }.outcome
        (outcome as? Outcome.Ok)?.value?.string("rev")?.let { catchUp(chatId, it) }
        return when ((outcome as? Outcome.Failed)?.reason) {
            null -> {
                // Answered without looking at the account, so the greeting has to tell.
                if (synchronized(lock) { refused != null }) greeting.ensure()
                // Within reach all along, but its app may have needed longer to start than a send waits.
                resumeWaiting()
                LiveUpdates.Answer.Ok
            }
            Failure.PhoneUnreachable, Failure.NoPhoneApp, Failure.Timeout, Failure.NotReady -> LiveUpdates.Answer.NoAnswer
            else -> LiveUpdates.Answer.Refused
        }
    }

    /** Loads again what was loaded at another revision than the phone has now: the event about it was lost. */
    private fun catchUp(chatId: String?, rev: String) {
        // A load that is running reads the present state anyway.
        fun Refresher.kickIf(loaded: String?) {
            if (loaded != null && loaded != rev && !isRunning) kick()
        }
        if (chatId == null) {
            shownFilters.value.keys.map { inboxes.getValue(it) }.forEach { it.refresher.kickIf(it.flow.value.value?.rev) }
        } else {
            synchronized(lock) { threads[chatId] }?.let { it.refresher.kickIf(it.flow.value.value?.rev) }
        }
    }

    private suspend fun fetchHello() {
        restored.join()
        val fetched = query("hello", Hello.serializer()) { put("appVersion", appVersion) }
        val hello = when (val outcome = fetched.outcome) {
            is Outcome.Ok -> outcome.value
            is Outcome.Failed -> {
                synchronized(lock) { helloFailure = outcome.reason }
                return
            }
        }
        val changed = synchronized(lock) {
            if (fetched.epoch != epoch) return@synchronized null
            helloFailure = null
            adopt(hello.account)
        }
        // Asked before something newer told of another account or of hidden content.
        if (changed == null) {
            greeting.kick()
            return
        }
        if (hello.hidden) hide(hello.unread)
        synchronized(lock) {
            helloDone = true
            helloState.value = hello
            if (!hello.hidden) scope.launch(io) { store.saveHello(hello) }
        }
        // Once: a phone that names an account and then refuses it must not be asked in a circle.
        if (synchronized(lock) { refusals } <= 1) accepted()
        if (changed) refreshVisible()
    }

    /** Under [lock]. Takes on the phone's account; true when everything of another one had to go for it. */
    private fun adopt(owner: String?): Boolean {
        if (owner == null || owner == account) return false
        val other = account != null
        // Without another account there is nothing to wipe, but a greeting that
        // is still on its way is out of date all the same.
        if (other) forget(null) else epoch++
        account = owner
        if (outbox.value.isNotEmpty()) {
            // Written before the account was known.
            outbox.update { all -> all.filter { it.account == null || it.account == owner }.map { it.copy(account = owner) } }
            scope.launch(io) { saveOutbox() }
        }
        scope.launch(io) { store.account = owner }
        return other
    }

    /** The account to put into a request, from the phone itself when it is not known yet. */
    private suspend fun knownAccount(): Outcome<String> {
        synchronized(lock) { account }?.let { return Outcome.Ok(it) }
        greeting.ensure().join()
        return synchronized(lock) {
            account?.let { Outcome.Ok(it) } ?: Outcome.Failed(helloFailure ?: Failure.NotReady)
        }
    }

    private fun onReported(secure: Boolean) {
        synchronized(lock) {
            if (reportedSecure == secure) return
            reportedSecure = secure
            scope.launch(io) { store.reportedSecure = secure }
        }
    }

    private fun refreshVisible() {
        refreshShownInboxes()
        live.chats().forEach { threadState(it).refresher.kick() }
    }

    private fun refreshShownInboxes() = shownFilters.value.keys.forEach { inboxes.getValue(it).refresher.kick() }

    /** One request, decoded. A hidden answer empties the watch before the caller sees it. */
    private suspend fun <T> query(
        method: String,
        decoder: DeserializationStrategy<T>,
        retryNotReady: Boolean = true,
        timeoutMs: Long = PhoneClient.TIMEOUT_MS,
        id: String = UUID.randomUUID().toString(),
        params: JsonObjectBuilder.() -> Unit,
    ): Fetched<T> = withContext(work) { ask(method, decoder, retryNotReady, timeoutMs, id, params) }

    private suspend fun <T> ask(
        method: String,
        decoder: DeserializationStrategy<T>,
        retryNotReady: Boolean,
        timeoutMs: Long,
        id: String,
        params: JsonObjectBuilder.() -> Unit,
    ): Fetched<T> {
        guardLock()
        var tries = 0
        while (true) {
            val sender = if (method in WITHOUT_ACCOUNT) null else when (val known = knownAccount()) {
                is Outcome.Ok -> known.value
                is Outcome.Failed -> return Fetched(if (known.reason in REFUSALS) NEVER else synchronized(lock) { epoch }, known)
            }
            val before = synchronized(lock) { epoch }
            val answer = client.call(method, id, timeoutMs) {
                sender?.let { put("account", it) }
                params()
            }
            // The lock may have been removed while this was under way.
            guardLock()
            if (answer is Outcome.Failed) {
                // The phone app is still starting; reads can simply be repeated.
                if (retryNotReady && answer.reason == Failure.NotReady && tries++ < 2) {
                    delay(NOT_READY_MS)
                    continue
                }
                when (answer.reason) {
                    Failure.ContentHidden -> hide(null)
                    Failure.Disabled -> disabled()
                    Failure.SignedOut -> if (method != "hello") signedOut(sender) else commit(before) { nobodySignedIn() }.also { if (!it) greeting.kick() }
                    else -> return Fetched(before, answer)
                }
                // A refusal is on every screen by now: there is nothing left to apply.
                return Fetched(if (answer.reason in REFUSALS) NEVER else synchronized(lock) { epoch }, answer)
            }
            if (sender != null) {
                synchronized(lock) { refusals = 0 }
                accepted()
            }
            val value = runCatching { WireJson.decodeFromJsonElement(decoder, (answer as Outcome.Ok).value) }
            return Fetched(before, value.fold({ Outcome.Ok(it) }, { Outcome.Failed(Failure.Internal) }))
        }
    }

    /** False when the content was wiped since [before]: the answer must then not bring it back. */
    private inline fun commit(before: Int, block: () -> Unit): Boolean = synchronized(lock) {
        (epoch == before).also { if (it) block() }
    }

    /**
     * Content fetched while the watch had a lock disappears together with that
     * lock: the phone would no longer send it, and may be out of reach to say so.
     */
    private fun guardLock() {
        val secure = transport.secure
        synchronized(lock) {
            val before = lastSecure
            if (before == secure) return
            lastSecure = secure
            if (before == true) wipe(Loaded(null), Loaded(null))
            scope.launch(io) { store.filledSecure = secure }
        }
    }

    /** `signed_out` for a request of [sender], or of the current account when that is null. */
    private fun signedOut(sender: String?) {
        synchronized(lock) {
            // An answer to the account before this one.
            if (sender != null && sender != account) return
            refusals++
            forget(Failure.SignedOut)
        }
        if (watched()) greeting.kick()
    }

    /** Under [lock]. The phone's own word: nothing to ask until something changes. */
    private fun nobodySignedIn() {
        refusals = 0
        forget(Failure.SignedOut)
    }

    /** Under [lock]. Nothing of an account that has gone may stay, unsent messages and recordings included. */
    private fun forget(reason: Failure?) {
        accounts++
        // What has been published up to now is the business of the one who has gone.
        if (newest > 0) newest++
        account = null
        outbox.value = emptyList()
        lanes.clear()
        reminders.clear()
        wipe(Loaded(null, error = reason), Loaded(null, error = reason))
        helloDone = false
        helloState.value = Hello()
        refused = reason
        scope.launch(io) {
            store.wipeAccount()
            reportWaiting()
        }
    }

    /** The feature is off on the phone: as for hidden content, but the user's unsent messages stay. */
    private fun disabled() = synchronized(lock) {
        val lists = Loaded<Inbox>(null, error = Failure.Disabled)
        val chats = Loaded<Thread>(null, error = Failure.Disabled)
        if (refused == Failure.Disabled && inboxes.values.all { it.flow.value.value == null }) {
            inboxes.values.forEach { it.flow.value = lists }
            threads.values.forEach { it.flow.value = chats }
        } else {
            wipe(lists, chats)
        }
        helloDone = false
        refused = Failure.Disabled
    }

    /** The phone answers normally again: old refusals go, and what is on screen loads. */
    private fun accepted() {
        synchronized(lock) {
            if (refused == null) return
            refused = null
            inboxes.values.forEach { state -> state.flow.update { it.withoutRefusal() } }
            threads.values.forEach { state -> state.flow.update { it.withoutRefusal() } }
        }
        refreshVisible()
    }

    private fun <T> Loaded<T>.withoutRefusal() = if (error != null && error in REFUSALS) copy(error = null) else this

    /** [updatedAt] is the phone's time. Never the watch's own, which may be ahead and make it ignore the next list. */
    private fun hide(unread: Int?, updatedAt: Long? = null) = synchronized(lock) {
        refused = null
        val main = inboxes.getValue(InboxFilter.Main).flow.value.value
        updatedAt?.let(::note)
        val hidden = Inbox(hidden = true, unread = unread ?: main?.unread ?: 0, updatedAt = updatedAt ?: newest)
        if (main?.hidden == true && threads.values.all { it.flow.value.value == null }) {
            inboxes.values.forEach { it.flow.value = Loaded(hidden) }
            if (main != hidden) saveInbox(InboxFilter.Main, hidden)
            return@synchronized
        }
        wipe(Loaded(hidden), Loaded(null, error = Failure.ContentHidden))
    }

    /**
     * Under [lock]. Unsent messages stay: they are the user's own and are not
     * shown while hidden. [inbox] is what the lists hold instead: nothing, or
     * a hidden list without chats.
     */
    private fun wipe(inbox: Loaded<Inbox>, thread: Loaded<Thread>) {
        epoch++
        contentAllowed = false
        inbox.value?.let { hidden -> helloState.update { it.copy(hidden = true, unread = hidden.unread) } }
        inboxes.values.forEach { it.flow.value = inbox; it.offset = 0 }
        threads.values.forEach { it.flow.value = thread; it.cacheRead = true }
        images.clear()
        privateRefs.clear()
        keepNewest()
        scope.launch(io) {
            store.wipeContent()
            inbox.value?.let { store.saveInbox(InboxFilter.Main, it) }
            updateSurfaces(inbox.value)
        }
    }

    private fun chat(chatId: String): Chat? = synchronized(lock) {
        threads[chatId]?.flow?.value?.value?.chat
            ?: inboxes.values.firstNotNullOfOrNull { state -> state.flow.value.value?.chats?.firstOrNull { it.id == chatId } }
    }

    /** Unknown chats count as disappearing ones, so their text stays off the disk. */
    private fun isEphemeral(chatId: String) = chat(chatId)?.ephemeral != false

    private fun loadedMessages(chatId: String): List<Message> =
        synchronized(lock) { threads[chatId]?.flow?.value?.value?.messages.orEmpty() }

    private fun String.isLocal() = startsWith(PendingSend.LOCAL_PREFIX)

    private fun JsonObject.string(key: String) = (this[key] as? JsonPrimitive)?.contentOrNull

    private companion object {
        const val PAGE = WatchStore.PAGE
        const val NEVER = -1
        const val MAX_REFRESH_PAGES = 4
        const val THREADS_IN_MEMORY = 6
        const val QUOTE_CHARS = 200
        const val SUGGESTIONS = 3
        const val SUGGESTION_CHARS = 400
        const val SEND_PREFIX = "send-"
        const val APP_LINK = "pl.personal.chat://chat"

        /** Voice and media: the phone first waits for the file or fetches it. */
        const val SLOW_MS = 80_000L
        const val TRANSCRIBE_MS = 120_000L

        /** One whole attempt: the greeting, a recording on its way, its answer. And some room for Play services. */
        const val PHONE_BACK_MS = PhoneClient.TIMEOUT_MS + 2 * SLOW_MS + 30_000L

        /** A newest time further ahead of the watch's clock than this comes from a wrong clock. */
        const val AHEAD_MS = 10 * 60_000L
        const val NOT_READY_MS = 2_000L
        const val UNSEEN_MS = 60_000L
        const val MEMORY_AUDIO_BYTES = 8 * 1024 * 1024
        const val KEEP_UNSENT_MS = 3 * 24 * 60 * 60_000L

        /** How long a message goes out by itself when the phone returns. */
        const val WAIT_MS = 24 * 60 * 60_000L
        const val LOOK_AGAIN_MS = 5_000L
        const val SEND_AGAIN_MS = 5_000L

        /** The phone may have acted; only a retry with the same action id can tell. */
        val UNCERTAIN = setOf(Failure.Timeout, Failure.Internal)
        val REFUSALS = setOf(Failure.SignedOut, Failure.Disabled)
        val WITHOUT_ACCOUNT = setOf("hello", "subscribe")

        /** The request has certainly not left the watch. */
        val NOT_REACHED = setOf(Failure.PhoneUnreachable, Failure.NoPhoneApp)
        val NOT_SENT = Outcome.Failed(Failure.PhoneUnreachable)
        val UNDER_WAY = setOf(PendingSend.SENDING, PendingSend.WAITING)
        val GONE = setOf(Failure.NotFound, Failure.NotAllowed, Failure.Unsupported, Failure.TooLarge)
    }
}

/** The chats on the tile. The phone has the same rule: `WatchPublished._drawn`. */
internal fun Inbox.recentChats(): List<Chat> =
    chats.take(confirmed ?: chats.size).filterNot { it.muted }.sortedByDescending { it.ts }.take(2)

/** Encoded images, least recently used out first, and the refs the phone said it does not have. */
internal class ImageMemory(private val maxBytes: Int) {
    private val entries = LinkedHashMap<String, ByteArray>(16, 0.75f, true)
    private val missing = HashMap<String, Long>()
    private var size = 0

    @Synchronized
    operator fun get(key: String): ByteArray? = entries[key]

    @Synchronized
    operator fun set(key: String, bytes: ByteArray) {
        size += bytes.size - (entries.put(key, bytes)?.size ?: 0)
        val oldest = entries.entries.iterator()
        while (size > maxBytes && oldest.hasNext()) {
            size -= oldest.next().value.size
            oldest.remove()
        }
    }

    @Synchronized
    fun missing(key: String, now: Long) = missing[key]?.let { now - it in 0 until MISSING_MS } == true

    @Synchronized
    fun setMissing(key: String, now: Long) {
        if (missing.size > 200) missing.clear()
        missing[key] = now
    }

    @Synchronized
    fun clear() {
        entries.clear()
        missing.clear()
        size = 0
    }

    private companion object { const val MISSING_MS = 60_000L }
}
