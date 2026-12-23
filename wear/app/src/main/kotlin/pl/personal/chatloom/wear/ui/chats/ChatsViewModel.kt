// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chats

import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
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

class SearchViewModel(private val repository: WatchRepository, private val query: String) : ViewModel() {
    private val _state = MutableStateFlow(Loaded<Inbox>(null))
    val state: StateFlow<Loaded<Inbox>> = _state

    init {
        search()
    }

    fun search() {
        _state.value = Loaded(null)
        viewModelScope.launch {
            _state.value = when (val result = repository.search(query)) {
                is Outcome.Ok -> Loaded(result.value)
                is Outcome.Failed -> Loaded(null, error = result.reason)
            }
        }
    }
}
