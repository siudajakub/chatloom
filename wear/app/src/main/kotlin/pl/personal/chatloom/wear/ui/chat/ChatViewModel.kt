// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.chats.Paging

/** One open conversation; the reply, message and voice screens above it share this instance. */
@OptIn(ExperimentalCoroutinesApi::class)
class ChatViewModel(
    private val repository: WatchRepository,
    val chatId: String,
    private val report: (Failure) -> Unit = {},
) : ViewModel() {
    private val attempt = MutableStateFlow(0)

    val thread: StateFlow<Loaded<Thread>> = attempt.flatMapLatest { repository.thread(chatId) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(3_000), Loaded(null))

    private val _retrying = MutableStateFlow(false)
    val retrying: StateFlow<Boolean> = _retrying

    private val _older = MutableStateFlow(Paging.Idle)
    val older: StateFlow<Paging> = _older

    private var markedUpTo: String? = null

    fun retryLoad() {
        if (_retrying.value) return
        _retrying.value = true
        val before = thread.value
        attempt.value++
        viewModelScope.launch {
            // The same failure again looks like no answer at all, hence the limit.
            withTimeoutOrNull(RetryMs) { thread.first { it != before } }
            _retrying.value = false
        }
    }

    fun loadOlder() {
        if (_older.value == Paging.Loading) return
        _older.value = Paging.Loading
        viewModelScope.launch {
            val result = repository.loadOlder(chatId)
            (result as? Outcome.Failed)?.let { report(it.reason) }
            _older.value = if (result is Outcome.Ok) Paging.Idle else Paging.Failed
        }
    }

    /**
     * The newest message has been readable on a lit screen. Said once per
     * message; a failed attempt may be repeated by the next look.
     */
    fun shown(messageId: String) {
        if (markedUpTo == messageId) return
        val before = markedUpTo
        markedUpTo = messageId
        viewModelScope.launch {
            val failed = repository.markRead(chatId, messageId) as? Outcome.Failed ?: return@launch
            report(failed.reason)
            if (markedUpTo == messageId) markedUpTo = before
        }
    }

    fun message(id: String): Message? = thread.value.value?.messages?.firstOrNull { it.id == id }

    private companion object {
        /** As long as the watch waits for a sleeping phone. */
        const val RetryMs = 55_000L
    }
}
