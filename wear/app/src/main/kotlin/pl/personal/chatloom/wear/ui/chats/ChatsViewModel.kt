// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chats

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Inbox
import pl.personal.chatloom.wear.data.InboxFilter
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.WatchRepository

enum class Paging { Idle, Loading, Failed }

/** The list always travels with its filter, so rows of one view never show under another's name. */
data class ChatsState(val filter: InboxFilter, val inbox: Loaded<Inbox> = Loaded(null))

@OptIn(ExperimentalCoroutinesApi::class)
class ChatsViewModel(
    private val repository: WatchRepository,
    private val saved: SavedStateHandle,
    private val report: (Failure) -> Unit = {},
) : ViewModel() {
    private val attempt = MutableStateFlow(0)
    private val filter = saved.getStateFlow(FilterKey, InboxFilter.Main.name).map(InboxFilter::valueOf)

    val state: StateFlow<ChatsState> = combine(filter, attempt, ::Pair)
        .flatMapLatest { (filter, _) -> repository.inbox(filter).map { ChatsState(filter, it) } }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(3_000), ChatsState(current()))

    private val _paging = MutableStateFlow(Paging.Idle)
    val paging: StateFlow<Paging> = _paging

    private val _retrying = MutableStateFlow(false)
    val retrying: StateFlow<Boolean> = _retrying

    private fun current() = InboxFilter.valueOf(saved[FilterKey] ?: InboxFilter.Main.name)

    fun select(filter: InboxFilter) {
        if (filter == current()) return
        _paging.value = Paging.Idle
        saved[FilterKey] = filter.name
    }

    fun retry() {
        if (_retrying.value) return
        _retrying.value = true
        attempt.value++
        viewModelScope.launch {
            repository.refreshInbox(current())
            _retrying.value = false
        }
    }

    fun loadMore() {
        if (_paging.value == Paging.Loading) return
        val filter = current()
        _paging.value = Paging.Loading
        viewModelScope.launch {
            val result = repository.loadMoreInbox(filter)
            (result as? Outcome.Failed)?.let { report(it.reason) }
            if (filter == current()) _paging.value = if (result is Outcome.Ok) Paging.Idle else Paging.Failed
        }
    }

    private companion object {
        const val FilterKey = "filter"
    }
}

/** What was asked for, and the answer to exactly that. */
data class SearchState(val query: String = "", val found: Loaded<Inbox> = Loaded(null))

class SearchViewModel(private val repository: WatchRepository, private val saved: SavedStateHandle) : ViewModel() {
    private val _state = MutableStateFlow(SearchState())
    val state: StateFlow<SearchState> = _state
    private var job: Job? = null

    /** To choose from before anything is typed, and to look through while the phone is away. */
    val recent: StateFlow<Loaded<Inbox>> = repository.inbox(InboxFilter.Main)
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(3_000), Loaded(null))

    init {
        saved.get<String>(QueryKey)?.let(::search)
    }

    fun search(text: String) {
        // Dictation ends a name like a sentence.
        val query = text.trim().trimEnd('.', '?', '!', ',')
        if (query.isEmpty()) return
        saved[QueryKey] = query
        _state.value = SearchState(query)
        job?.cancel()
        job = viewModelScope.launch {
            val result = repository.search(query)
            ensureActive()
            _state.value = SearchState(query, if (result is Outcome.Failed) Loaded(null, error = result.reason) else Loaded((result as Outcome.Ok).value))
        }
    }

    fun again() = search(_state.value.query)

    private companion object {
        const val QueryKey = "q"
    }
}

/** As the phone searches: every word somewhere in the name. */
internal fun Inbox.named(query: String): Inbox {
    val words = query.lowercase().split(Regex("\\s+"))
    return copy(chats = chats.filter { chat -> chat.title.lowercase().let { title -> words.all(title::contains) } }, hasMore = false)
}
