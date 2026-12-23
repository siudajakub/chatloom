// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.state

import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.Settings
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Chat
import androidx.compose.material.icons.automirrored.outlined.Login
import androidx.compose.material.icons.outlined.CloudOff
import androidx.compose.material.icons.outlined.ErrorOutline
import androidx.compose.material.icons.outlined.HourglassEmpty
import androidx.compose.material.icons.outlined.InstallMobile
import androidx.compose.material.icons.outlined.Lock
import androidx.compose.material.icons.outlined.PhonelinkLock
import androidx.compose.material.icons.outlined.PhonelinkOff
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material.icons.outlined.SearchOff
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Smartphone
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.SurfaceTransformation
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.lazy.rememberTransformationSpec
import androidx.wear.compose.material3.lazy.transformedHeight
import pl.personal.chatloom.wear.ui.LocalApp
import pl.personal.chatloom.wear.ui.components.ActionButton
import pl.personal.chatloom.wear.ui.components.WakingPhone
import pl.personal.chatloom.wear.ui.components.rememberSlow
import pl.personal.chatloom.wear.ui.theme.Ink
import pl.personal.chatloom.wear.ui.theme.Radius
import pl.personal.chatloom.wear.ui.theme.Type

data class StateAction(val label: String, val icon: ImageVector, val enabled: Boolean = true, val run: () -> Unit)

/** A whole screen saying what is wrong and the one thing to do about it. */
@Composable
fun StateScreen(icon: ImageVector, title: String, body: String, action: StateAction? = null) {
    val state = rememberTransformingLazyColumnState()
    val spec = rememberTransformationSpec()
    ScreenScaffold(state) { padding ->
        TransformingLazyColumn(
            Modifier.fillMaxSize(), state, padding,
            verticalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterVertically),
        ) {
            item {
                Box(Modifier.size(40.dp).clip(Radius.Pill).background(Ink.Surface), Alignment.Center) {
                    Icon(icon, null, Modifier.size(22.dp), tint = Ink.TextSecondary)
                }
            }
            item {
                Text(title, Modifier.padding(horizontal = 12.dp).semantics { heading() }, style = Type.Title, color = Ink.Text, textAlign = TextAlign.Center)
            }
            item { Text(body, Modifier.padding(horizontal = 10.dp), style = Type.Preview, color = Ink.TextSecondary, textAlign = TextAlign.Center) }
            action?.let {
                item {
                    ActionButton(
                        it.label, it.run, Modifier.padding(top = 4.dp).transformedHeight(this, spec),
                        icon = it.icon, filled = true, enabled = it.enabled, transformation = SurfaceTransformation(spec),
                    )
                }
            }
        }
    }
}

/** [retrying]: the phone may take most of a minute to wake up, and a second tap would not hurry it. */
@Composable
fun BlockedScreen(blocked: Blocked, retrying: Boolean = false, onRetry: () -> Unit) {
    val app = LocalApp.current
    val context = LocalContext.current
    val slow = rememberSlow(retrying)
    val retry = StateAction(
        if (slow) WakingPhone else if (retrying) "Trying…" else "Try again", Icons.Outlined.Refresh, enabled = !retrying, run = onRetry,
    )
    val openPhone = StateAction("Open on phone", Icons.Outlined.Smartphone) {
        app.act("open", "Couldn't open", { app.say("Check your phone") }) { openOnPhone(null) }
    }
    when (blocked) {
        Blocked.Loading -> Unit
        Blocked.Hidden -> {
            val settings = Intent(Settings.ACTION_SECURITY_SETTINGS)
            StateScreen(
                Icons.Outlined.Lock, "Chats are hidden", "Set a screen lock on this watch to read chats here.",
                StateAction("Settings", Icons.Outlined.Settings) {
                    try {
                        context.startActivity(settings)
                    } catch (_: ActivityNotFoundException) {
                        context.startActivity(Intent(Settings.ACTION_SETTINGS))
                    }
                },
            )
        }
        Blocked.Disabled -> StateScreen(
            Icons.Outlined.PhonelinkLock, "Watch access is off", "Turn it on in the ChatLoom settings on your phone.", retry,
        )
        Blocked.SignedOut -> StateScreen(
            Icons.AutoMirrored.Outlined.Login, "Signed out", "Sign in to ChatLoom on your phone.", openPhone,
        )
        Blocked.NoPhoneApp -> StateScreen(
            Icons.Outlined.InstallMobile, "ChatLoom isn't on your phone", "Install or update it on the phone paired with this watch.", retry,
        )
        Blocked.PhoneUnreachable -> StateScreen(
            Icons.Outlined.PhonelinkOff, "Phone not connected", "Chats come from your phone. Keep it on and connected.", retry,
        )
        Blocked.NotReady -> StateScreen(
            Icons.Outlined.HourglassEmpty, "Not ready yet", "Open ChatLoom on your phone and finish signing in.", openPhone,
        )
        Blocked.NeedsReview -> StateScreen(
            Icons.Outlined.ErrorOutline, "Check your phone", "ChatLoom has a security question that only your phone can show.", openPhone,
        )
        Blocked.NotFound -> StateScreen(Icons.Outlined.SearchOff, "Chat not found", "It may have been removed or merged.")
        Blocked.Failed -> StateScreen(Icons.Outlined.CloudOff, "Couldn't load", "Something went wrong between the watch and your phone.", retry)
    }
}

@Composable
fun EmptyScreen(title: String, body: String) = StateScreen(Icons.AutoMirrored.Outlined.Chat, title, body)
