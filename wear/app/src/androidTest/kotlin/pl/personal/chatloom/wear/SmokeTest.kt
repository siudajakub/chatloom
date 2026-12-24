// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear

import android.content.Context
import android.content.Intent
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.hasContentDescription
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createEmptyComposeRule
import androidx.compose.ui.test.performClick
import androidx.test.core.app.ActivityScenario
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import pl.personal.chatloom.wear.demo.DemoActivity
import pl.personal.chatloom.wear.ui.components.WakingPhone

/** On a real watch system image, with no phone and no pairing. */
@OptIn(ExperimentalTestApi::class)
@RunWith(AndroidJUnit4::class)
class SmokeTest {
    @get:Rule val rule = createEmptyComposeRule()
    private val context: Context = ApplicationProvider.getApplicationContext()

    @Test fun startsWithoutAPhone() {
        ActivityScenario.launch<MainActivity>(Intent(context, MainActivity::class.java)).use {
            // Both are short: the placeholder comes after a moment and gives way to words.
            val waiting = hasContentDescription("Loading chats") or hasText(WakingPhone)
            val alone = hasText("Phone not connected") or hasText("Phone app not found")
            rule.waitUntilAtLeastOneExists(waiting or alone, 20_000)
        }
    }

    @Test fun opensAChatAndTheReplyScreen() {
        ActivityScenario.launch<DemoActivity>(Intent(context, DemoActivity::class.java)).use {
            val row = hasContentDescription("Anna Nowak", substring = true)
            rule.waitUntilAtLeastOneExists(row, 20_000)
            rule.onNode(row).performClick()
            rule.waitUntilAtLeastOneExists(hasText("See you at six by the main entrance"), 20_000)
            rule.onNode(hasText("Reply")).performClick()
            rule.waitUntilAtLeastOneExists(hasContentDescription("Dictate or type"), 20_000)
        }
    }
}
