// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.state

import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Link
import pl.personal.chatloom.wear.data.Loaded

fun failureText(failure: Failure): String = when (failure) {
    Failure.PhoneUnreachable -> "Phone not connected"
    Failure.NoPhoneApp -> "ChatLoom not found on your phone"
    Failure.Disabled -> "Turned off on your phone"
    Failure.SignedOut -> "Sign in on your phone"
    Failure.NotReady -> "ChatLoom is not ready on your phone"
    Failure.ContentHidden -> "Set a screen lock on this watch"
    Failure.NotFound -> "No longer available"
    Failure.NotAllowed -> "Not possible in this chat"
    Failure.NeedsReview -> "Open ChatLoom on your phone to check"
    Failure.Unsupported -> "Not supported here"
    Failure.TooLarge -> "Too large for the watch"
    Failure.Timeout -> "Your phone didn't answer"
    Failure.Internal -> "Something went wrong"
}

/** Under "Try again" for suggested replies, where the usual words would point to the wrong thing. */
fun suggestFailureText(failure: Failure): String = when (failure) {
    Failure.NotReady -> "Not available right now"
    Failure.NotAllowed -> "Not available in this chat"
    Failure.Timeout -> "No answer in time"
    Failure.Internal -> "No suggestions this time"
    else -> failureText(failure)
}

/** What a content screen shows in place of its content. */
enum class Blocked { Loading, Hidden, Disabled, SignedOut, NoPhoneApp, PhoneUnreachable, NotReady, NeedsReview, NotFound, Failed }

/** After these answers nothing that came from the phone may stay on the screen. */
val Failure.closes get() = this == Failure.ContentHidden || this == Failure.SignedOut || this == Failure.Disabled

/**
 * Null means "show the content". Cached content survives a lost phone, but
 * not a lock or a switched-off watch: those must take it off the screen.
 */
fun blocked(loaded: Loaded<*>, link: Link, hidden: Boolean): Blocked? = when {
    hidden || loaded.error == Failure.ContentHidden -> Blocked.Hidden
    loaded.error == Failure.SignedOut -> Blocked.SignedOut
    loaded.error == Failure.Disabled -> Blocked.Disabled
    loaded.value != null -> null
    else -> when (loaded.error) {
        Failure.NoPhoneApp -> Blocked.NoPhoneApp
        Failure.PhoneUnreachable, Failure.Timeout -> Blocked.PhoneUnreachable
        Failure.NotReady -> Blocked.NotReady
        Failure.NeedsReview -> Blocked.NeedsReview
        Failure.NotFound -> Blocked.NotFound
        null -> when (link) {
            Link.NoPhoneApp -> Blocked.NoPhoneApp
            Link.PhoneUnreachable -> Blocked.PhoneUnreachable
            else -> Blocked.Loading
        }
        else -> Blocked.Failed
    }
}

val Link.offline get() = this == Link.PhoneUnreachable || this == Link.NoPhoneApp

fun Failure.blocked(): Blocked = when (this) {
    Failure.SignedOut -> Blocked.SignedOut
    Failure.Disabled -> Blocked.Disabled
    else -> Blocked.Hidden
}
