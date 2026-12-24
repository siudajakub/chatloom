// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.ui.state

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import pl.personal.chatloom.wear.data.Failure
import pl.personal.chatloom.wear.data.Loaded
import pl.personal.chatloom.wear.ui.LocalApp

/**
 * Watches what a content screen shows. An answer that forbids content closes
 * everything. Content that turns into nothing without a reason was taken back
 * as well (the watch lost its lock, another account signed in); a first load
 * starts with nothing and is left alone.
 */
@Composable
fun GuardContent(loaded: Loaded<*>, hidden: Boolean = false) {
    val app = LocalApp.current
    val had = remember { booleanArrayOf(false) }
    LaunchedEffect(loaded, hidden) {
        val lost = had[0] && loaded.value == null
        had[0] = loaded.value != null
        val reason = loaded.error
        when {
            hidden -> app.close(Failure.ContentHidden)
            reason != null -> app.report(reason)
            lost -> app.wipe()
        }
    }
}
