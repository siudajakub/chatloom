// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.chat

import androidx.compose.runtime.Immutable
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
import pl.personal.chatloom.wear.data.Outcome
import pl.personal.chatloom.wear.data.Thread
import pl.personal.chatloom.wear.data.WatchRepository
import pl.personal.chatloom.wear.ui.chats.Paging

/**
 * Replies the user has asked for. Only ever in memory: a generated text is
 * neither stored nor sent before the user takes it.
 */
@Immutable
data class Suggestions(
    val replyTo: String?,
    /** The newest message at that time; once there is another, these are out of date. */
    val newest: String,
    val texts: List<String> = emptyList(),
    /** All that were shown, for "More" to bring other ones. */
    val seen: List<String> = emptyList(),
    val busy: Boolean = false,
    val failure: Failure? = null,
) {
    fun fits(replyTo: String?, newest: String?) = this.replyTo == replyTo && this.newest == newest
}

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

    private val _suggestions = MutableStateFlow<Suggestions?>(null)
    val suggestions: StateFlow<Suggestions?> = _suggestions

    /** The suggestion under review; its screen gets it from here, because an address is saved with the app's state. */
    var picked: String? = null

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

    /** Asks once, and again only when the user says so. [onArrived] is told whether they replace earlier ones. */
    fun suggest(replyTo: String?, onArrived: (more: Boolean) -> Unit) {
        val newest = thread.value.newest ?: return
        val before = _suggestions.value?.takeIf { it.fits(replyTo, newest) } ?: Suggestions(replyTo, newest)
        if (before.busy) return
        val asked = before.copy(busy = true, failure = null)
        _suggestions.value = asked
        viewModelScope.launch {
            val result = repository.suggest(chatId, replyTo, asked.seen)
            (result as? Outcome.Failed)?.let { report(it.reason) }
            // The user has asked anew since, for another message.
            if (_suggestions.value !== asked) return@launch
            when (result) {
                is Outcome.Failed -> _suggestions.value = asked.copy(busy = false, failure = result.reason)
                is Outcome.Ok -> {
                    _suggestions.value = asked.copy(texts = result.value, seen = (asked.seen + result.value).takeLast(MostAvoided), busy = false)
                    if (thread.value.newest == newest) onArrived(asked.texts.isNotEmpty())
                }
            }
        }
    }

    private companion object {
        /** The most a request may name: four rounds. */
        const val MostAvoided = 12

        /** As long as the watch waits for a sleeping phone. */
        const val RetryMs = 55_000L
    }
}
