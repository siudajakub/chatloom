// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.data.Message
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.chats.Paging

/** One open conversation; the reply, message and voice screens above it share this instance. */
@OptIn(ExperimentalCoroutinesApi::class)
class ChatViewModel(private val repository: WatchRepository, val chatId: String) : ViewModel() {
    private val attempt = MutableStateFlow(0)

    val thread: StateFlow<Loaded<Thread>> = attempt.flatMapLatest { repository.thread(chatId) }
        .stateIn(viewModelScope, SharingStarted.WhileSubscribed(3_000), Loaded(null))

    private val _older = MutableStateFlow(Paging.Idle)
    val older: StateFlow<Paging> = _older

    private var markedUpTo: String? = null

    fun retryLoad() {
        attempt.value++
    }

    fun loadOlder() {
        if (_older.value == Paging.Loading) return
        _older.value = Paging.Loading
        viewModelScope.launch {
            _older.value = if (repository.loadOlder(chatId) is Outcome.Ok) Paging.Idle else Paging.Failed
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
            if (repository.markRead(chatId, messageId) is Outcome.Failed && markedUpTo == messageId) markedUpTo = before
        }
    }

    fun message(id: String): Message? = thread.value.value?.messages?.firstOrNull { it.id == id }
}
