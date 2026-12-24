// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui

import android.text.format.DateFormat
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.wear.compose.material3.Text
import java.time.Clock
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map

/**
 * Minute-precise "now". Handed out as a state, so that only the words that
 * change are composed again, see [TimedText].
 */
val LocalNow = staticCompositionLocalOf<State<Long>> { mutableLongStateOf(0L) }

/** Told the id of each row as it is composed; only a test listens. */
val LocalProbe = staticCompositionLocalOf<((String) -> Unit)?> { null }

/** Marks data that never changes in place: a row given an equal value is not composed again. */
@Immutable
data class Fixed<T>(val value: T)

/** One part of a state, so that the rest of it can change without composing the reader again. [key]: what [pick] depends on. */
@Composable
fun <T, R> StateFlow<T>.select(key: Any? = null, pick: (T) -> R): State<R> {
    val flow = this
    val slice = remember(flow, key) { flow.map(pick).distinctUntilChanged() }
    val first = remember(flow, key) { pick(flow.value) }
    return slice.collectAsStateWithLifecycle(first)
}

/** As [select], but also while nobody looks: for what must be known before the screen lights up again. */
@Composable
internal fun <T, R> StateFlow<T>.selectAlways(pick: (T) -> R): State<R> {
    val flow = this
    val slice = remember(flow) { mutableStateOf(pick(flow.value)) }
    LaunchedEffect(flow) { flow.collect { slice.value = pick(it) } }
    return slice
}

/** Ticks at each full minute, and at once when [owner] starts again; between the two there is no timer. */
@Composable
internal fun rememberMinute(clock: Clock, owner: LifecycleOwner): State<Long> = produceState(clock.millis(), clock, owner) {
    owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
        while (true) {
            value = clock.millis()
            delay(MinuteMs - value % MinuteMs)
        }
    }
}

/** The system's 12 or 24 hours, read again whenever the user comes back from the settings. */
@Composable
internal fun rememberTimes(clock: Clock, owner: LifecycleOwner): Times {
    val context = LocalContext.current
    val hours24 by produceState(DateFormat.is24HourFormat(context), owner) {
        owner.repeatOnLifecycle(Lifecycle.State.STARTED) { value = DateFormat.is24HourFormat(context) }
    }
    return remember(clock, hours24) { Times(clock.zone, hours24) }
}

/** A text that depends on the time, and is composed again only when its words change. */
@Composable
fun TimedText(
    style: TextStyle,
    color: Color,
    modifier: Modifier = Modifier,
    textAlign: TextAlign? = null,
    maxLines: Int = Int.MAX_VALUE,
    key: Any? = null,
    words: Times.(now: Long) -> String,
) {
    val times = LocalTimes.current
    val now = LocalNow.current
    val text by remember(times, now, key) { derivedStateOf { times.words(now.value) } }
    Text(text, modifier, style = style, color = color, textAlign = textAlign, maxLines = maxLines)
}

/**
 * The lifecycle for the screens: the activity's own, held at CREATED while
 * [resting]. A dimmed activity stays started, but nobody reads it: this ends
 * its live updates, timers and polling as if it had been left.
 */
@Composable
internal fun rememberScreenLifecycle(resting: Boolean): LifecycleOwner {
    val parent = LocalLifecycleOwner.current
    val owner = remember(parent) { ScreenLifecycle(parent.lifecycle.currentState, resting) }
    DisposableEffect(owner, parent) {
        val observer = LifecycleEventObserver { _, event -> owner.follow(event.targetState) }
        parent.lifecycle.addObserver(observer)
        onDispose { parent.lifecycle.removeObserver(observer) }
    }
    SideEffect { owner.rest(resting) }
    return owner
}

private class ScreenLifecycle(private var parent: Lifecycle.State, private var resting: Boolean) : LifecycleOwner {
    private val registry = LifecycleRegistry(this)
    override val lifecycle: Lifecycle get() = registry

    init {
        // Navigation needs an owner that exists already in the first composition.
        registry.currentState = Lifecycle.State.CREATED
        apply()
    }

    fun follow(state: Lifecycle.State) {
        parent = state
        apply()
    }

    fun rest(value: Boolean) {
        if (resting == value) return
        resting = value
        apply()
    }

    private fun apply() {
        val highest = if (resting) Lifecycle.State.CREATED else Lifecycle.State.RESUMED
        registry.currentState =
            if (parent == Lifecycle.State.DESTROYED) parent else parent.coerceIn(Lifecycle.State.CREATED, highest)
    }
}

private const val MinuteMs = 60_000L
